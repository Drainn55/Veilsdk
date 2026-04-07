// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {FHE, euint32, ebool} from "@fhenixprotocol/cofhe-contracts/FHE.sol";
import {InEuint32} from "@fhenixprotocol/cofhe-contracts/ICofhe.sol";

/**
 * @title  PrivateHiringWithEscrow
 * @notice Fhenix CoFHE-powered private hiring marketplace with escrow, reputation, and salary benchmarking.
 */
contract PrivateHiringWithEscrow {

    uint256 public constant DEFAULT_OFFER_TTL  = 7 days;
    uint256 public constant MIN_PENALTY_BOND   = 0.01 ether;
    uint256 public constant REPUTATION_SLASH   = 3;
    uint256 public constant REPUTATION_GAIN    = 1;
    uint256 public constant MIN_BENCHMARK_SIZE = 5;

    uint256 public jobCounter;
    uint256 public candidateCounter;
    bool    private _locked;
    address public arbitrator;
    address public treasury;

    mapping(bytes32 => euint32) public benchmarkSum;
    mapping(bytes32 => uint256) public benchmarkCount;
    mapping(bytes32 => bool)    public benchmarkResolved;
    mapping(bytes32 => uint32)  public benchmarkResult;

    enum DisputeStatus { None, Raised, Resolved }

    struct Job {
        uint256 id;
        string  title;
        string  description;
        address employer;
        euint32 salaryMin;
        euint32 salaryMax;
        uint256 escrowBalance;
        uint256 penaltyBond;
        uint256 deadline;
        bool    isActive;
        bool    singleHire;
    }

    struct Application {
        uint256 jobId;
        uint256 candidateId;
        ebool   isMatchedEnc;
        bool    matchResolved;
        bool    matchResult;
        bool    matchComputed;
        bool    offerMade;
        ebool   offerValidEnc;
        bool    offerResolved;
        bool    offerValid;
        bool    offerAccepted;
        bool    paid;
        bool    withdrawn;
        euint32 offeredSalary;
        uint256 offeredEthAmount;
        uint256 offerExpiresAt;
        DisputeStatus dispute;
        address       disputeRaisedBy;
        string        disputeReason;
    }

    struct ReputationScore {
        uint256 positive;
        uint256 negative;
        uint256 totalActivity;
    }

    mapping(uint256 => Job) public jobs;
    mapping(uint256 => address) public candidateUser;
    mapping(uint256 => euint32) public candidateSalary;
    mapping(uint256 => string[]) public candidateSkills;
    mapping(uint256 => mapping(string => bool)) public verifiedSkills;
    mapping(uint256 => mapping(uint256 => Application)) public applications;
    mapping(uint256 => uint256[]) public jobApplicants;
    mapping(uint256 => mapping(uint256 => bool)) public hasApplied;
    mapping(address => uint256) public addressToCandidate;
    mapping(address => ReputationScore) public employerRep;
    mapping(address => ReputationScore) public candidateRep;
    mapping(address => bool) public isVerifier;

    event JobCreated(uint256 indexed jobId, address indexed employer, uint256 deadline, uint256 penaltyBond);
    event JobFunded(uint256 indexed jobId, uint256 amount);
    event JobClosed(uint256 indexed jobId);
    event JobSalaryRangeUpdated(uint256 indexed jobId);
    event CandidateRegistered(uint256 indexed candidateId, address indexed user);
    event CandidateSalaryUpdated(uint256 indexed candidateId);
    event SkillVerified(uint256 indexed candidateId, string skill, address verifier);
    event Applied(uint256 indexed jobId, uint256 indexed candidateId);
    event ApplicationWithdrawn(uint256 indexed jobId, uint256 indexed candidateId);
    event MatchComputed(uint256 indexed jobId, uint256 indexed candidateId);
    event MatchResolved(uint256 indexed jobId, uint256 indexed candidateId, bool result);
    event OfferMade(uint256 indexed jobId, uint256 indexed candidateId, uint256 ethAmount, uint256 expiresAt);
    event OfferResolved(uint256 indexed jobId, uint256 indexed candidateId, bool isValid);
    event OfferAccepted(uint256 indexed jobId, uint256 indexed candidateId);
    event OfferRejected(uint256 indexed jobId, uint256 indexed candidateId);
    event OfferExpired(uint256 indexed jobId, uint256 indexed candidateId);
    event PaymentReleased(uint256 indexed jobId, uint256 indexed candidateId, uint256 amount);
    event EscrowWithdrawn(uint256 indexed jobId, uint256 amount);
    event PenaltyBondSlashed(uint256 indexed jobId, address employer, uint256 amount, string reason);
    event PenaltyBondReturned(uint256 indexed jobId, address employer, uint256 amount);
    event DisputeRaised(uint256 indexed jobId, uint256 indexed candidateId, address by, string reason);
    event DisputeResolved(uint256 indexed jobId, uint256 indexed candidateId, address winner);
    event ReputationUpdated(address indexed user, bool isEmployer, int256 delta, string reason);
    event BenchmarkUpdated(bytes32 indexed roleHash, uint256 newCount);
    event BenchmarkResolved(bytes32 indexed roleHash, uint32 avgSalary);

    modifier noReentrant() {
        require(!_locked, "Reentrant call");
        _locked = true;
        _;
        _locked = false;
    }

    modifier onlyEmployer(uint256 jobId) {
        require(msg.sender == jobs[jobId].employer, "Not the employer");
        _;
    }

    modifier onlyArbitrator() {
        require(msg.sender == arbitrator, "Not arbitrator");
        _;
    }

    modifier jobExists(uint256 jobId) {
        require(jobs[jobId].employer != address(0), "Job does not exist");
        _;
    }

    constructor(address _arbitrator, address _treasury) {
        arbitrator = _arbitrator;
        treasury = _treasury;
    }

    function setVerifier(address verifier, bool status) external onlyArbitrator {
        isVerifier[verifier] = status;
    }

    function createJob(string calldata _title, string calldata _description, InEuint32 calldata _min, InEuint32 calldata _max, uint256 _deadline, bool _single) external payable {
        require(_deadline == 0 || _deadline > block.timestamp, "Past deadline");
        require(msg.value >= MIN_PENALTY_BOND, "Bond too low");
        jobCounter++;
        jobs[jobCounter] = Job({
            id: jobCounter,
            title: _title,
            description: _description,
            employer: msg.sender,
            salaryMin: FHE.asEuint32(_min),
            salaryMax: FHE.asEuint32(_max),
            escrowBalance: 0,
            penaltyBond: msg.value,
            deadline: _deadline,
            isActive: true,
            singleHire: _single
        });
        emit JobCreated(jobCounter, msg.sender, _deadline, msg.value);
    }

    function fundJob(uint256 jobId) external payable jobExists(jobId) onlyEmployer(jobId) {
        jobs[jobId].escrowBalance += msg.value;
        emit JobFunded(jobId, msg.value);
    }

    function updateSalaryRange(uint256 jobId, InEuint32 calldata _min, InEuint32 calldata _max) external onlyEmployer(jobId) {
        uint256[] storage apps = jobApplicants[jobId];
        for (uint256 i = 0; i < apps.length; i++) {
            require(!applications[jobId][apps[i]].offerAccepted && !applications[jobId][apps[i]].matchComputed, "Locked");
        }
        jobs[jobId].salaryMin = FHE.asEuint32(_min);
        jobs[jobId].salaryMax = FHE.asEuint32(_max);
        emit JobSalaryRangeUpdated(jobId);
    }

    function closeJob(uint256 jobId) external onlyEmployer(jobId) {
        jobs[jobId].isActive = false;
        emit JobClosed(jobId);
        _tryReturnBond(jobId);
    }

    function _tryReturnBond(uint256 jobId) internal {
        Job storage job = jobs[jobId];
        if (job.penaltyBond == 0) return;
        uint256[] storage apps = jobApplicants[jobId];
        for (uint256 i = 0; i < apps.length; i++) {
            if (applications[jobId][apps[i]].dispute == DisputeStatus.Raised) return;
        }
        uint256 bond = job.penaltyBond;
        job.penaltyBond = 0;
        (bool ok,) = job.employer.call{value: bond}("");
        require(ok, "Fail");
        emit PenaltyBondReturned(jobId, job.employer, bond);
    }

    function registerCandidate(InEuint32 calldata _salary, string[] calldata _skills) external {
        require(addressToCandidate[msg.sender] == 0, "Registered");
        candidateCounter++;
        candidateUser[candidateCounter] = msg.sender;
        candidateSalary[candidateCounter] = FHE.asEuint32(_salary);
        candidateSkills[candidateCounter] = _skills;
        addressToCandidate[msg.sender] = candidateCounter;
        emit CandidateRegistered(candidateCounter, msg.sender);
    }

    function updateExpectedSalary(InEuint32 calldata _salary) external {
        uint256 cid = addressToCandidate[msg.sender];
        require(cid != 0, "Not candidate");
        candidateSalary[cid] = FHE.asEuint32(_salary);
        emit CandidateSalaryUpdated(cid);
    }

    function verifySkill(uint256 cid, string calldata skill) external {
        require(isVerifier[msg.sender], "Not verifier");
        verifiedSkills[cid][skill] = true;
        emit SkillVerified(cid, skill, msg.sender);
    }

    function applyToJob(uint256 jobId) external jobExists(jobId) {
        uint256 cid = addressToCandidate[msg.sender];
        require(cid != 0 && !hasApplied[jobId][cid] && jobs[jobId].isActive, "Invalid app");
        if (jobs[jobId].deadline > 0) require(block.timestamp <= jobs[jobId].deadline, "Passed");
        applications[jobId][cid].jobId = jobId;
        applications[jobId][cid].candidateId = cid;
        hasApplied[jobId][cid] = true;
        jobApplicants[jobId].push(cid);
        emit Applied(jobId, cid);
    }

    function withdrawApplication(uint256 jobId) external {
        uint256 cid = addressToCandidate[msg.sender];
        require(hasApplied[jobId][cid] && !applications[jobId][cid].offerMade && !applications[jobId][cid].withdrawn, "Cannot");
        applications[jobId][cid].withdrawn = true;
        emit ApplicationWithdrawn(jobId, cid);
    }

    function computeMatch(uint256 jobId, uint256 cid) external onlyEmployer(jobId) {
        require(hasApplied[jobId][cid] && !applications[jobId][cid].withdrawn, "Invalid app");
        ebool matched = FHE.and(FHE.gte(candidateSalary[cid], jobs[jobId].salaryMin), FHE.lte(candidateSalary[cid], jobs[jobId].salaryMax));
        applications[jobId][cid].isMatchedEnc = matched;
        applications[jobId][cid].matchComputed = true;
        FHE.decrypt(matched);
        emit MatchComputed(jobId, cid);
    }

    function resolveMatch(uint256 jobId, uint256 cid) external {
        (bool result, bool ready) = FHE.getDecryptResultSafe(applications[jobId][cid].isMatchedEnc);
        if (ready) {
            applications[jobId][cid].matchResolved = true;
            applications[jobId][cid].matchResult = result;
            emit MatchResolved(jobId, cid, result);
        }
    }

    function makeOffer(uint256 jobId, uint256 cid, InEuint32 calldata _salary, uint256 eth, uint256 ttl) external onlyEmployer(jobId) {
        Application storage app = applications[jobId][cid];
        Job storage job = jobs[jobId];
        require(app.matchResolved && app.matchResult && !app.offerMade && job.escrowBalance >= eth && !app.offerAccepted, "Invalid offer");
        euint32 offered = FHE.asEuint32(_salary);
        ebool valid = FHE.and(FHE.gte(offered, job.salaryMin), FHE.lte(offered, job.salaryMax));
        app.offeredSalary = offered;
        app.offerValidEnc = valid;
        app.offerMade = true;
        app.offeredEthAmount = eth;
        app.offerExpiresAt = block.timestamp + (ttl == 0 ? DEFAULT_OFFER_TTL : ttl);
        job.escrowBalance -= eth;
        FHE.decrypt(valid);
        emit OfferMade(jobId, cid, eth, app.offerExpiresAt);
    }

    function resolveOffer(uint256 jobId, uint256 cid) external {
        (bool result, bool ready) = FHE.getDecryptResultSafe(applications[jobId][cid].offerValidEnc);
        if (ready) {
            applications[jobId][cid].offerResolved = true;
            applications[jobId][cid].offerValid = result;
            emit OfferResolved(jobId, cid, result);
        }
    }

    function acceptOffer(uint256 jobId) external {
        uint256 cid = addressToCandidate[msg.sender];
        Application storage app = applications[jobId][cid];
        require(app.offerMade && app.offerResolved && app.offerValid && !app.offerAccepted && block.timestamp <= app.offerExpiresAt, "Invalid accept");
        app.offerAccepted = true;
        candidateRep[msg.sender].positive += REPUTATION_GAIN;
        candidateRep[msg.sender].totalActivity += 1;
        emit OfferAccepted(jobId, cid);
    }

    function rejectOffer(uint256 jobId) external {
        uint256 cid = addressToCandidate[msg.sender];
        Application storage app = applications[jobId][cid];
        require(app.offerMade && !app.offerAccepted, "No offer");
        jobs[jobId].escrowBalance += app.offeredEthAmount;
        app.offeredEthAmount = 0;
        app.offerMade = false;
        app.offerResolved = false;
        emit OfferRejected(jobId, cid);
    }

    function expireOffer(uint256 jobId, uint256 cid) external {
        Application storage app = applications[jobId][cid];
        require(app.offerMade && !app.offerAccepted && block.timestamp > app.offerExpiresAt, "Not expired");
        jobs[jobId].escrowBalance += app.offeredEthAmount;
        app.offeredEthAmount = 0;
        app.offerMade = false;
        app.offerResolved = false;
        emit OfferExpired(jobId, cid);
    }

    function releasePayment(uint256 jobId, uint256 cid) external noReentrant onlyEmployer(jobId) {
        Application storage app = applications[jobId][cid];
        Job storage job = jobs[jobId];
        require(app.offerAccepted && !app.paid && app.dispute != DisputeStatus.Raised, "Invalid payment");
        uint256 amt = app.offeredEthAmount;
        app.offeredEthAmount = 0;
        app.paid = true;
        (bool ok,) = candidateUser[cid].call{value: amt}("");
        require(ok, "Fail");
        employerRep[msg.sender].positive += REPUTATION_GAIN;
        employerRep[msg.sender].totalActivity += 1;
        _updateBenchmark(job.title, app.offeredSalary);
        emit PaymentReleased(jobId, cid, amt);
        if (job.singleHire) {
            job.isActive = false;
            emit JobClosed(jobId);
        }
        if (!job.isActive) _tryReturnBond(jobId);
    }

    function withdrawEscrow(uint256 jobId, uint256 amt) external noReentrant onlyEmployer(jobId) {
        require(jobs[jobId].escrowBalance >= amt, "Low bal");
        jobs[jobId].escrowBalance -= amt;
        (bool ok,) = msg.sender.call{value: amt}("");
        require(ok, "Fail");
        emit EscrowWithdrawn(jobId, amt);
    }

    function raiseDispute(uint256 jobId, uint256 cid, string calldata reason) external {
        require(msg.sender == jobs[jobId].employer || msg.sender == candidateUser[cid], "Party");
        require(applications[jobId][cid].dispute == DisputeStatus.None && bytes(reason).length > 0, "Invalid");
        applications[jobId][cid].dispute = DisputeStatus.Raised;
        applications[jobId][cid].disputeReason = reason;
        emit DisputeRaised(jobId, cid, msg.sender, reason);
    }

    function resolveDispute(uint256 jobId, uint256 cid, address winner, bool slash) external noReentrant onlyArbitrator {
        Application storage app = applications[jobId][cid];
        Job storage job = jobs[jobId];
        require(app.dispute == DisputeStatus.Raised, "No dispute");
        app.dispute = DisputeStatus.Resolved;
        uint256 amt = app.offeredEthAmount;
        app.offeredEthAmount = 0;
        if (winner == address(0)) job.escrowBalance += amt;
        else if (amt > 0) { (bool ok,) = winner.call{value: amt}(""); require(ok); }
        if (slash && job.penaltyBond > 0) {
            uint256 bond = job.penaltyBond;
            job.penaltyBond = 0;
            (bool ok,) = treasury.call{value: bond}(""); require(ok);
            employerRep[job.employer].negative += REPUTATION_SLASH;
            emit PenaltyBondSlashed(jobId, job.employer, bond, app.disputeReason);
        }
        emit DisputeResolved(jobId, cid, winner);
    }

    function _updateBenchmark(string memory title, euint32 salary) internal {
        bytes32 h = keccak256(abi.encodePacked(title));
        benchmarkSum[h] = benchmarkCount[h] == 0 ? salary : FHE.add(benchmarkSum[h], salary);
        benchmarkCount[h]++;
        emit BenchmarkUpdated(h, benchmarkCount[h]);
    }

    function requestBenchmarkDecryption(bytes32 roleHash) external onlyArbitrator {
        require(benchmarkCount[roleHash] >= MIN_BENCHMARK_SIZE, "Too small");
        FHE.decrypt(benchmarkSum[roleHash]);
    }

    function resolveBenchmark(bytes32 roleHash) external {
        (uint32 sum, bool ready) = FHE.getDecryptResultSafe(benchmarkSum[roleHash]);
        if (ready) {
            uint32 avg = sum / uint32(benchmarkCount[roleHash]);
            benchmarkResult[roleHash] = avg;
            benchmarkResolved[roleHash] = true;
            emit BenchmarkResolved(roleHash, avg);
        }
    }

    function getApplicants(uint256 j) external view returns (uint256[] memory) { return jobApplicants[j]; }
    function getReputation(address u, bool isEmp) external view returns (uint256 pos, uint256 neg, uint256 act) {
        ReputationScore storage r = isEmp ? employerRep[u] : candidateRep[u];
        return (r.positive, r.negative, r.totalActivity);
    }
    function getApplication(uint256 j, uint256 c) external view returns (bool comp, bool res, bool win, bool off, bool vld, bool acc, bool paid, uint256 eth, DisputeStatus disp) {
        Application storage a = applications[j][c];
        return (a.matchComputed, a.matchResolved, a.matchResult, a.offerMade, a.offerValid, a.offerAccepted, a.paid, a.offeredEthAmount, a.dispute);
    }
    function getSkills(uint256 cid) external view returns (string[] memory) { return candidateSkills[cid]; }
}
