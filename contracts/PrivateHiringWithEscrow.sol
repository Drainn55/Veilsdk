// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {FHE, euint32, ebool, eaddress} from "@fhenixprotocol/cofhe-contracts/FHE.sol";
import {InEuint32} from "@fhenixprotocol/cofhe-contracts/ICofhe.sol";

/**
 * @title  PrivateHiringWithEscrowCoFHE
 * @notice Fhenix CoFHE-powered private job marketplace.
 *         Adapted from Native FHE to CoFHE (Collaborative FHE) pattern.
 */
contract PrivateHiringWithEscrow {

    // =========================================================
    // CONSTANTS
    // =========================================================

    uint256 public constant DEFAULT_OFFER_TTL    = 7 days;
    uint256 public constant DISPUTE_WINDOW       = 3 days;

    // =========================================================
    // STATE
    // =========================================================

    uint256 public jobCounter;
    uint256 public candidateCounter;
    bool    private _locked;

    address public arbitrator;

    // =========================================================
    // ENUMS
    // =========================================================

    enum DisputeStatus { None, Raised, Resolved }

    // =========================================================
    // STRUCTS
    // =========================================================

    struct Job {
        uint256 id;
        string  title;
        string  description;
        address employer;

        euint32 salaryMin;
        euint32 salaryMax;

        uint256 escrowBalance;
        uint256 deadline;
        bool    isActive;
        bool    singleHire;
    }

    struct Candidate {
        uint256 id;
        address user;
        euint32 expectedSalary;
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

    // =========================================================
    // MAPPINGS
    // =========================================================

    mapping(uint256 => Job)        public jobs;
    mapping(uint256 => Candidate)  public candidates;
    mapping(uint256 => mapping(uint256 => Application)) public applications;
    mapping(uint256 => uint256[])  public jobApplicants;
    mapping(uint256 => mapping(uint256 => bool)) public hasApplied;
    mapping(address => uint256)    public addressToCandidate;

    // =========================================================
    // EVENTS
    // =========================================================

    event JobCreated(uint256 indexed jobId, address indexed employer, uint256 deadline);
    event JobFunded(uint256 indexed jobId, uint256 amount);
    event JobClosed(uint256 indexed jobId);
    event JobSalaryRangeUpdated(uint256 indexed jobId);

    event CandidateRegistered(uint256 indexed candidateId, address indexed user);
    event CandidateSalaryUpdated(uint256 indexed candidateId);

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

    event DisputeRaised(uint256 indexed jobId, uint256 indexed candidateId, address by, string reason);
    event DisputeResolved(uint256 indexed jobId, uint256 indexed candidateId, address winner);

    // =========================================================
    // MODIFIERS
    // =========================================================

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

    modifier activeJob(uint256 jobId) {
        require(jobs[jobId].isActive, "Job is not active");
        if (jobs[jobId].deadline > 0) {
            require(block.timestamp <= jobs[jobId].deadline, "Job deadline passed");
        }
        _;
    }

    // =========================================================
    // CONSTRUCTOR
    // =========================================================

    constructor(address _arbitrator) {
        arbitrator = _arbitrator;
    }

    // =========================================================
    // 1. CREATE JOB
    // =========================================================

    function createJob(
        string    calldata _title,
        string    calldata _description,
        InEuint32 calldata _salaryMin,
        InEuint32 calldata _salaryMax,
        uint256            _deadline,
        bool               _singleHire
    ) external {
        require(_deadline == 0 || _deadline > block.timestamp, "Deadline in past");

        jobCounter++;

        jobs[jobCounter] = Job({
            id:            jobCounter,
            title:         _title,
            description:   _description,
            employer:      msg.sender,
            salaryMin:     FHE.asEuint32(_salaryMin),
            salaryMax:     FHE.asEuint32(_salaryMax),
            escrowBalance: 0,
            deadline:      _deadline,
            isActive:      true,
            singleHire:    _singleHire
        });

        emit JobCreated(jobCounter, msg.sender, _deadline);
    }

    // =========================================================
    // 2. UPDATE SALARY RANGE
    // =========================================================

    function updateSalaryRange(
        uint256   jobId,
        InEuint32 calldata _newMin,
        InEuint32 calldata _newMax
    ) external jobExists(jobId) onlyEmployer(jobId) {
        uint256[] storage applicants = jobApplicants[jobId];
        for (uint256 i = 0; i < applicants.length; i++) {
            require(
                !applications[jobId][applicants[i]].matchComputed,
                "Cannot update: match already computed"
            );
        }

        jobs[jobId].salaryMin = FHE.asEuint32(_newMin);
        jobs[jobId].salaryMax = FHE.asEuint32(_newMax);

        emit JobSalaryRangeUpdated(jobId);
    }

    // =========================================================
    // 3. FUND ESCROW
    // =========================================================

    function fundJob(uint256 jobId)
        external payable
        jobExists(jobId)
        onlyEmployer(jobId)
    {
        require(msg.value > 0, "Must send ETH");
        jobs[jobId].escrowBalance += msg.value;
        emit JobFunded(jobId, msg.value);
    }

    // =========================================================
    // 4. CLOSE JOB
    // =========================================================

    function closeJob(uint256 jobId)
        external
        jobExists(jobId)
        onlyEmployer(jobId)
    {
        jobs[jobId].isActive = false;
        emit JobClosed(jobId);
    }

    // =========================================================
    // 5. REGISTER CANDIDATE
    // =========================================================

    function registerCandidate(InEuint32 calldata _expectedSalary) external {
        require(addressToCandidate[msg.sender] == 0, "Already registered");

        candidateCounter++;

        candidates[candidateCounter] = Candidate({
            id:             candidateCounter,
            user:           msg.sender,
            expectedSalary: FHE.asEuint32(_expectedSalary)
        });

        addressToCandidate[msg.sender] = candidateCounter;

        emit CandidateRegistered(candidateCounter, msg.sender);
    }

    // =========================================================
    // 6. UPDATE EXPECTED SALARY
    // =========================================================

    function updateExpectedSalary(InEuint32 calldata _newSalary) external {
        uint256 candidateId = addressToCandidate[msg.sender];
        require(candidateId != 0, "Not registered");

        candidates[candidateId].expectedSalary = FHE.asEuint32(_newSalary);

        emit CandidateSalaryUpdated(candidateId);
    }

    // =========================================================
    // 7. APPLY
    // =========================================================

    function applyToJob(uint256 jobId)
        external
        jobExists(jobId)
        activeJob(jobId)
    {
        uint256 candidateId = addressToCandidate[msg.sender];
        require(candidateId != 0, "Register first");
        require(!hasApplied[jobId][candidateId], "Already applied");

        applications[jobId][candidateId] = Application({
            jobId:            jobId,
            candidateId:      candidateId,
            isMatchedEnc:     FHE.asEbool(false),
            matchResolved:    false,
            matchResult:      false,
            matchComputed:    false,
            offerMade:        false,
            offerValidEnc:    FHE.asEbool(false),
            offerResolved:    false,
            offerValid:       false,
            offerAccepted:    false,
            paid:             false,
            withdrawn:        false,
            offeredSalary:    FHE.asEuint32(0),
            offeredEthAmount: 0,
            offerExpiresAt:   0,
            dispute:          DisputeStatus.None,
            disputeRaisedBy:  address(0),
            disputeReason:    ""
        });

        hasApplied[jobId][candidateId] = true;
        jobApplicants[jobId].push(candidateId);

        emit Applied(jobId, candidateId);
    }

    // =========================================================
    // 8. WITHDRAW APPLICATION
    // =========================================================

    function withdrawApplication(uint256 jobId) external {
        uint256 candidateId = addressToCandidate[msg.sender];
        require(candidateId != 0, "Not a candidate");

        Application storage app = applications[jobId][candidateId];
        require(hasApplied[jobId][candidateId], "No application");
        require(!app.offerMade,    "Offer already made");
        require(!app.withdrawn,    "Already withdrawn");

        app.withdrawn = true;

        emit ApplicationWithdrawn(jobId, candidateId);
    }

    // =========================================================
    // 9. COMPUTE MATCH
    // =========================================================

    function computeMatch(uint256 jobId, uint256 candidateId)
        external
        jobExists(jobId)
        onlyEmployer(jobId)
    {
        require(hasApplied[jobId][candidateId], "No application");
        Application storage app = applications[jobId][candidateId];
        require(!app.withdrawn, "Application withdrawn");

        Job       storage job  = jobs[jobId];
        Candidate storage cand = candidates[candidateId];

        ebool aboveMin = FHE.gte(cand.expectedSalary, job.salaryMin);
        ebool belowMax = FHE.lte(cand.expectedSalary, job.salaryMax);
        ebool matched  = FHE.and(aboveMin, belowMax);

        app.isMatchedEnc = matched;
        app.matchComputed = true;

        // Trigger CoFHE decryption
        FHE.decrypt(matched);

        emit MatchComputed(jobId, candidateId);
    }

    // =========================================================
    // 10. RESOLVE MATCH
    // =========================================================

    function resolveMatch(uint256 jobId, uint256 candidateId) external {
        Application storage app = applications[jobId][candidateId];
        require(app.matchComputed, "Match not computed");
        require(!app.matchResolved, "Already resolved");

        (bool decryptedResult, bool isReady) = FHE.getDecryptResultSafe(app.isMatchedEnc);

        if (isReady) {
            app.matchResolved = true;
            app.matchResult = decryptedResult;
            emit MatchResolved(jobId, candidateId, decryptedResult);
        }
    }

    // =========================================================
    // 11. MAKE OFFER
    // =========================================================

    function makeOffer(
        uint256   jobId,
        uint256   candidateId,
        InEuint32 calldata _offeredSalary,
        uint256   ethAmount,
        uint256   _offerTTL
    )
        external
        jobExists(jobId)
        onlyEmployer(jobId)
    {
        Application storage app = applications[jobId][candidateId];
        Job         storage job = jobs[jobId];

        require(app.matchResolved,           "Resolve match first");
        require(app.matchResult,             "Match was unsuccessful");
        require(!app.offerMade,              "Offer already made");
        require(!app.withdrawn,              "Candidate withdrew");
        require(job.escrowBalance >= ethAmount, "Insufficient escrow");
        require(ethAmount > 0,               "ETH amount required");

        euint32 offered = FHE.asEuint32(_offeredSalary);

        ebool aboveMin = FHE.gte(offered, job.salaryMin);
        ebool belowMax = FHE.lte(offered, job.salaryMax);
        ebool valid    = FHE.and(aboveMin, belowMax);

        app.offeredSalary    = offered;
        app.offerValidEnc    = valid;
        app.offerMade        = true;

        job.escrowBalance   -= ethAmount;
        app.offeredEthAmount = ethAmount;

        uint256 ttl          = _offerTTL == 0 ? DEFAULT_OFFER_TTL : _offerTTL;
        app.offerExpiresAt   = block.timestamp + ttl;

        // Trigger decryption for offer validity
        FHE.decrypt(valid);

        emit OfferMade(jobId, candidateId, ethAmount, app.offerExpiresAt);
    }

    // =========================================================
    // 12. RESOLVE OFFER
    // =========================================================

    function resolveOffer(uint256 jobId, uint256 candidateId) external {
        Application storage app = applications[jobId][candidateId];
        require(app.offerMade, "No offer made");
        require(!app.offerResolved, "Already resolved");

        (bool decryptedResult, bool isReady) = FHE.getDecryptResultSafe(app.offerValidEnc);

        if (isReady) {
            app.offerResolved = true;
            app.offerValid = decryptedResult;
            emit OfferResolved(jobId, candidateId, decryptedResult);
        }
    }

    // =========================================================
    // 13. EXPIRE OFFER
    // =========================================================

    function expireOffer(uint256 jobId, uint256 candidateId) external {
        Application storage app = applications[jobId][candidateId];
        require(app.offerMade,                      "No active offer");
        require(!app.offerAccepted,                 "Already accepted");
        require(block.timestamp > app.offerExpiresAt, "Offer not expired yet");

        jobs[jobId].escrowBalance += app.offeredEthAmount;
        app.offeredEthAmount = 0;
        app.offerMade        = false;
        app.offerResolved    = false;
        app.offerValid       = false;

        emit OfferExpired(jobId, candidateId);
    }

    // =========================================================
    // 14. ACCEPT OFFER
    // =========================================================

    function acceptOffer(uint256 jobId) external {
        uint256 candidateId = addressToCandidate[msg.sender];
        require(candidateId != 0, "Not a candidate");

        Application storage app = applications[jobId][candidateId];
        require(app.offerMade,                          "No offer");
        require(app.offerResolved,                      "Offer not resolved");
        require(app.offerValid,                         "Offer invalid (out of range)");
        require(!app.offerAccepted,                     "Already accepted");
        require(block.timestamp <= app.offerExpiresAt,  "Offer expired");

        app.offerAccepted = true;

        emit OfferAccepted(jobId, candidateId);
    }

    // =========================================================
    // 15. REJECT OFFER
    // =========================================================

    function rejectOffer(uint256 jobId) external {
        uint256 candidateId = addressToCandidate[msg.sender];
        require(candidateId != 0, "Not a candidate");

        Application storage app = applications[jobId][candidateId];
        require(app.offerMade,      "No offer");
        require(!app.offerAccepted, "Already accepted");

        jobs[jobId].escrowBalance += app.offeredEthAmount;
        app.offeredEthAmount = 0;
        app.offerMade        = false;
        app.offerResolved    = false;
        app.offerValid       = false;

        emit OfferRejected(jobId, candidateId);
    }

    // =========================================================
    // 16. RELEASE PAYMENT
    // =========================================================

    function releasePayment(uint256 jobId, uint256 candidateId)
        external
        noReentrant
        jobExists(jobId)
        onlyEmployer(jobId)
    {
        Application storage app = applications[jobId][candidateId];
        Candidate   storage cand = candidates[candidateId];

        require(app.offerAccepted, "Offer not accepted");
        require(!app.paid,          "Already paid");
        require(app.dispute != DisputeStatus.Raised, "Dispute active");

        app.paid = true;
        uint256 amount = app.offeredEthAmount;
        app.offeredEthAmount = 0;

        (bool success, ) = cand.user.call{value: amount}("");
        require(success, "ETH transfer failed");

        if (jobs[jobId].singleHire) {
            jobs[jobId].isActive = false;
            emit JobClosed(jobId);
        }

        emit PaymentReleased(jobId, candidateId, amount);
    }

    // =========================================================
    // 17. WITHDRAW ESCROW
    // =========================================================

    function withdrawEscrow(uint256 jobId, uint256 amount)
        external
        noReentrant
        jobExists(jobId)
        onlyEmployer(jobId)
    {
        Job storage job = jobs[jobId];
        require(job.escrowBalance >= amount, "Insufficient balance");

        job.escrowBalance -= amount;

        (bool success, ) = job.employer.call{value: amount}("");
        require(success, "ETH transfer failed");

        emit EscrowWithdrawn(jobId, amount);
    }

    // =========================================================
    // 18. DISPUTES
    // =========================================================

    function raiseDispute(uint256 jobId, uint256 candidateId, string calldata reason) external {
        Application storage app = applications[jobId][candidateId];
        Job         storage job = jobs[jobId];
        Candidate   storage cand = candidates[candidateId];

        require(msg.sender == job.employer || msg.sender == cand.user, "Not authorized");
        require(app.offerAccepted, "No contract exists");
        require(!app.paid, "Already paid");
        require(app.dispute == DisputeStatus.None, "Dispute already exists");

        app.dispute         = DisputeStatus.Raised;
        app.disputeRaisedBy = msg.sender;
        app.disputeReason   = reason;

        emit DisputeRaised(jobId, candidateId, msg.sender, reason);
    }

    function resolveDispute(uint256 jobId, uint256 candidateId, address winner)
        external
        noReentrant
        onlyArbitrator
    {
        Application storage app = applications[jobId][candidateId];
        Job         storage job = jobs[jobId];
        Candidate   storage cand = candidates[candidateId];

        require(app.dispute == DisputeStatus.Raised, "No active dispute");
        require(winner == job.employer || winner == cand.user, "Invalid winner");

        app.dispute = DisputeStatus.Resolved;

        uint256 amount = app.offeredEthAmount;
        app.offeredEthAmount = 0;

        if (winner == job.employer) {
            job.escrowBalance += amount;
        } else {
            app.paid = true;
            (bool success, ) = cand.user.call{value: amount}("");
            require(success, "ETH transfer failed");
        }

        emit DisputeResolved(jobId, candidateId, winner);
    }
}
