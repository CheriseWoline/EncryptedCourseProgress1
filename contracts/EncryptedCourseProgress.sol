// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/**
 * EncryptedCourseProgress
 *
 * Privacy-preserving proof-of-education:
 * - Each course module has an encrypted passing score threshold.
 * - Learners submit encrypted scores per module.
 * - The contract evaluates pass/fail fully under encryption.
 * - Raw scores and pass/fail stay private; users can decrypt
 *   their own values via the Relayer SDK (userDecrypt flow).
 * - Optionally, users can "opt-in" to a public certificate
 *   by making their pass flag publicly decryptable.
 *
 * Design notes:
 * - Uses Zama FHEVM official Solidity library.
 * - No deprecated FHE APIs are used.
 * - No FHE ops in view/pure functions (views only expose handles).
 * - Access control via FHE.allow / FHE.allowThis / FHE.allowTransient.
 * - Public certificates use FHE.makePubliclyDecryptable.
 */

import {
  FHE,
  ebool,
  euint16,
  externalEuint16
} from "@fhevm/solidity/lib/FHE.sol";

import { ZamaEthereumConfig } from "@fhevm/solidity/config/ZamaConfig.sol";

contract EncryptedCourseProgress is ZamaEthereumConfig {
  // -------- Ownable --------
  address public owner;

  modifier onlyOwner() {
    require(msg.sender == owner, "Not owner");
    _;
  }

  constructor() {
    owner = msg.sender;
  }

  function transferOwnership(address newOwner) external onlyOwner {
    require(newOwner != address(0), "zero owner");
    owner = newOwner;
  }

  // -------- Simple nonReentrant guard (future-proof for payable flows) --------
  uint256 private _locked = 1;

  modifier nonReentrant() {
    require(_locked == 1, "reentrancy");
    _locked = 2;
    _;
    _locked = 1;
  }

  // ---------------------------------------------------------------------------
  // Course modules configuration (encrypted policy per module)
  // ---------------------------------------------------------------------------

  struct ModuleConfig {
    bool exists;
    uint256 prerequisiteModuleId; // 0 if no prerequisite (or custom graph)
    euint16 ePassingScore;        // encrypted minimum score required to pass
  }

  // moduleId => ModuleConfig
  mapping(uint256 => ModuleConfig) private modules;

  event ModuleCreated(uint256 indexed moduleId, uint256 prerequisiteModuleId);
  event ModuleUpdated(uint256 indexed moduleId);
  event ModulePassingScoreUpdated(uint256 indexed moduleId);

  /**
   * Create a new course module with an encrypted passing score.
   *
   * @param moduleId            Arbitrary identifier (e.g. 1,2,3,...).
   * @param prerequisiteModuleId Id of previous module, 0 if none.
   * @param encPassingScore     External encrypted passing score handle.
   * @param proof               Coprocessor attestation for encPassingScore.
   */
  function createModule(
    uint256 moduleId,
    uint256 prerequisiteModuleId,
    externalEuint16 encPassingScore,
    bytes calldata proof
  ) external onlyOwner {
    require(!modules[moduleId].exists, "Module already exists");

    euint16 ePass = FHE.fromExternal(encPassingScore, proof);

    // Contract needs long-term access to this encrypted threshold
    FHE.allowThis(ePass);

    modules[moduleId] = ModuleConfig({
      exists: true,
      prerequisiteModuleId: prerequisiteModuleId,
      ePassingScore: ePass
    });

    emit ModuleCreated(moduleId, prerequisiteModuleId);
    emit ModulePassingScoreUpdated(moduleId);
  }

  /**
   * Update prerequisite and/or encrypted passing score for an existing module.
   * Passing score update is optional (pass zero-handle + empty proof to skip).
   */
  function updateModule(
    uint256 moduleId,
    uint256 newPrerequisiteModuleId,
    externalEuint16 encPassingScore,
    bytes calldata proof
  ) external onlyOwner {
    ModuleConfig storage M = modules[moduleId];
    require(M.exists, "Module does not exist");

    M.prerequisiteModuleId = newPrerequisiteModuleId;

    // Optional update of passing score:
    if (proof.length != 0) {
      euint16 ePass = FHE.fromExternal(encPassingScore, proof);
      FHE.allowThis(ePass);
      M.ePassingScore = ePass;
      emit ModulePassingScoreUpdated(moduleId);
    }

    emit ModuleUpdated(moduleId);
  }

  /**
   * Lightweight metadata getter (no FHE operations).
   */
  function getModuleMeta(uint256 moduleId)
    external
    view
    returns (bool exists, uint256 prerequisiteModuleId)
  {
    ModuleConfig storage M = modules[moduleId];
    return (M.exists, M.prerequisiteModuleId);
  }

  // ---------------------------------------------------------------------------
  // Learner progress (encrypted scores and encrypted pass flags)
  // ---------------------------------------------------------------------------

  struct ModuleProgress {
    euint16 eScore;  // encrypted score submitted by learner
    ebool   ePassed; // encrypted pass flag (score >= ePassingScore)
    bool    decided; // true if at least one submission was processed
  }

  // learner => moduleId => progress
  mapping(address => mapping(uint256 => ModuleProgress)) private progress;

  event ModuleAttemptSubmitted(
    address indexed learner,
    uint256 indexed moduleId,
    bytes32 scoreHandle,
    bytes32 passHandle
  );

  event PublicCertificateEnabled(
    address indexed learner,
    uint256 indexed moduleId,
    bytes32 passHandle
  );

  /**
   * Submit encrypted score for a module.
   *
   * Frontend flow (high-level):
   * 1) Encrypt score off-chain with Relayer SDK (createEncryptedInput).
   * 2) Get externalEuint16 + proof from Gateway.
   * 3) Call this function with encScore + proof.
   * 4) Use getMyModuleHandles(...) + userDecrypt(...) to display result.
   */
  function submitModuleAttempt(
    uint256 moduleId,
    externalEuint16 encScore,
    bytes calldata proof
  ) external nonReentrant {
    ModuleConfig storage M = modules[moduleId];
    require(M.exists, "Module does not exist");

    ModuleProgress storage P = progress[msg.sender][moduleId];

    // Ingest encrypted score
    euint16 eScore = FHE.fromExternal(encScore, proof);

    // Authorize contract and learner on this ciphertext
    FHE.allowThis(eScore);
    FHE.allow(eScore, msg.sender);

    // Compare to encrypted passing score (all under FHE)
    ebool ePassed = FHE.ge(eScore, M.ePassingScore);

    // Persist progress
    P.eScore  = eScore;
    P.ePassed = ePassed;
    P.decided = true;

    // Ensure contract keeps rights on stored ciphertexts
    FHE.allowThis(P.eScore);
    FHE.allowThis(P.ePassed);

    // Allow learner to decrypt pass/fail privately
    FHE.allow(P.ePassed, msg.sender);
    FHE.allow(P.eScore, msg.sender);

    emit ModuleAttemptSubmitted(
      msg.sender,
      moduleId,
      FHE.toBytes32(P.eScore),
      FHE.toBytes32(P.ePassed)
    );
  }

  // ---------------------------------------------------------------------------
  // Optional: opt-in public certificate
  // ---------------------------------------------------------------------------

  /**
   * Allow the learner to turn their pass flag for a module into a
   * publicly decryptable certificate.
   *
   * After calling this, anyone can call publicDecrypt on the passHandle
   * from getModulePassHandlePublic(...) to verify completion on-chain.
   *
   * NOTE: This is irreversible from a privacy perspective.
   */
  function enablePublicCertificate(uint256 moduleId) external nonReentrant {
    ModuleProgress storage P = progress[msg.sender][moduleId];
    require(P.decided, "No attempt for module");

    // Make sure contract still has access before updating flags
    FHE.allowThis(P.ePassed);

    // Make pass flag globally decryptable
    FHE.makePubliclyDecryptable(P.ePassed);

    emit PublicCertificateEnabled(
      msg.sender,
      moduleId,
      FHE.toBytes32(P.ePassed)
    );
  }

  // ---------------------------------------------------------------------------
  // Getters (handles only, no FHE ops)
  // ---------------------------------------------------------------------------

  /**
   * Returns encrypted handles for the caller's module state:
   * - scoreHandle:  encrypted score (userDecrypt only).
   * - passHandle:   encrypted pass flag (userDecrypt; may also be public if
   *                 enablePublicCertificate was called).
   * - decided:      whether any attempt was processed.
   */
  function getMyModuleHandles(uint256 moduleId)
    external
    view
    returns (bytes32 scoreHandle, bytes32 passHandle, bool decided)
  {
    ModuleProgress storage P = progress[msg.sender][moduleId];
    return (
      FHE.toBytes32(P.eScore),
      FHE.toBytes32(P.ePassed),
      P.decided
    );
  }

  /**
   * Returns the encrypted pass handle for a learner's module.
   *
   * - If the learner has NOT enabled a public certificate, only they (via
   *   userDecrypt and ACL) will be able to decrypt this handle.
   * - If they DID enable a public certificate, anyone can publicDecrypt it.
   */
  function getModulePassHandlePublic(address learner, uint256 moduleId)
    external
    view
    returns (bytes32 passHandle, bool decided)
  {
    ModuleProgress storage P = progress[learner][moduleId];
    return (FHE.toBytes32(P.ePassed), P.decided);
  }

  /**
   * Helper to expose the encrypted passing score handle for a module
   * (e.g. for analytics or off-chain verification flows).
   *
   * NOTE: This handle is not publicly decryptable by default.
   * Only parties with ACL rights (typically this contract) can use it.
   */
  function getModulePolicyHandle(uint256 moduleId)
    external
    view
    onlyOwner
    returns (bytes32 passingScoreHandle)
  {
    ModuleConfig storage M = modules[moduleId];
    require(M.exists, "Module does not exist");
    return FHE.toBytes32(M.ePassingScore);
  }
}
