// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {IStakingPool} from "../interfaces/IStakingPool.sol";
import {PoolConstants} from "../pool/PoolConstants.sol";

/// @title StakingTimelock
/// @notice The owner of the staking system: a TimelockController whose guardian can be replaced
///         without the guardian's consent (spec 12.3). The guardian is a canceller and could
///         cancel any normal operation, its own replacement included. A replacement proposed here
///         waits the same delay but is not an operation, so `cancel` does not reach it.
contract StakingTimelock is TimelockController {
    /// @notice How long a replacement may run once it is ready. After that it needs a new proposal
    ///         and a new delay.
    uint256 public constant REPLACEMENT_WINDOW = 14 days;

    /// @notice Time from which a proposed replacement may run, by its id; 0 = not proposed.
    mapping(bytes32 replacementId => uint256) public replacementReadyAt;

    event GuardianReplacementProposed(
        bytes32 indexed replacementId,
        address indexed oldGuardian,
        address indexed newGuardian,
        address[] pools,
        uint256 readyAt
    );
    event GuardianReplacementCancelled(bytes32 indexed replacementId);
    event GuardianReplaced(bytes32 indexed replacementId, address indexed oldGuardian, address indexed newGuardian);

    error InvalidGuardian(address guardian);
    /// @notice The canceller role ends only through `replaceGuardian` or a timelock operation.
    error CancellerCannotRenounce();
    error ReplacementAlreadyProposed(bytes32 replacementId);
    /// @notice `readyAt` is 0 if the replacement was never proposed.
    error ReplacementNotReady(bytes32 replacementId, uint256 readyAt);
    error ReplacementExpired(bytes32 replacementId, uint256 expiredAt);

    constructor(uint256 minDelay, address[] memory proposers, address[] memory executors, address admin)
        TimelockController(minDelay, proposers, executors, admin)
    {}

    /// @notice Starts the delay for replacing the guardian here and in `pools`. Proposer only.
    /// @param pools Pools owned by this timelock whose guardian becomes `newGuardian`.
    function proposeGuardianReplacement(address oldGuardian, address newGuardian, address[] calldata pools)
        external
        onlyRole(PROPOSER_ROLE)
        returns (bytes32 replacementId)
    {
        if (newGuardian == address(0) || newGuardian == oldGuardian) revert InvalidGuardian(newGuardian);
        if (!hasRole(CANCELLER_ROLE, oldGuardian)) revert InvalidGuardian(oldGuardian);
        replacementId = hashReplacement(oldGuardian, newGuardian, pools);
        uint256 readyAt = replacementReadyAt[replacementId];
        // slither-disable-next-line timestamp (triaged in docs/static-analysis.md)
        if (readyAt != 0 && block.timestamp < readyAt + REPLACEMENT_WINDOW) {
            revert ReplacementAlreadyProposed(replacementId);
        }
        readyAt = block.timestamp + getMinDelay();
        replacementReadyAt[replacementId] = readyAt;
        emit GuardianReplacementProposed(replacementId, oldGuardian, newGuardian, pools, readyAt);
    }

    /// @notice Withdraws a proposed replacement. Proposer only: the guardian has no say in it.
    function cancelGuardianReplacement(bytes32 replacementId) external onlyRole(PROPOSER_ROLE) {
        if (replacementReadyAt[replacementId] == 0) revert ReplacementNotReady(replacementId, 0);
        delete replacementReadyAt[replacementId];
        emit GuardianReplacementCancelled(replacementId);
    }

    /// @notice Runs a proposed replacement after the delay, within REPLACEMENT_WINDOW. Executor
    ///         only. The old guardian must still hold the canceller role; it loses the role, and
    ///         each pool ends the old guardian's pauses.
    function replaceGuardian(address oldGuardian, address newGuardian, address[] calldata pools)
        external
        onlyRole(EXECUTOR_ROLE)
    {
        bytes32 replacementId = hashReplacement(oldGuardian, newGuardian, pools);
        uint256 readyAt = replacementReadyAt[replacementId];
        // slither-disable-next-line timestamp (triaged in docs/static-analysis.md)
        if (readyAt == 0 || block.timestamp < readyAt) revert ReplacementNotReady(replacementId, readyAt);
        uint256 expiresAt = readyAt + REPLACEMENT_WINDOW;
        // slither-disable-next-line timestamp (triaged in docs/static-analysis.md)
        if (block.timestamp >= expiresAt) revert ReplacementExpired(replacementId, expiresAt);
        // Another replacement may have run since the proposal: this one is stale then.
        if (!hasRole(CANCELLER_ROLE, oldGuardian)) revert InvalidGuardian(oldGuardian);
        delete replacementReadyAt[replacementId];
        _revokeRole(CANCELLER_ROLE, oldGuardian);
        _grantRole(CANCELLER_ROLE, newGuardian);
        emit GuardianReplaced(replacementId, oldGuardian, newGuardian);
        for (uint256 i; i < pools.length; ++i) {
            // slither-disable-next-line calls-loop (triaged in docs/static-analysis.md)
            IStakingPool(pools[i]).setRole(PoolConstants.ROLE_GUARDIAN, newGuardian);
        }
    }

    /// @notice Gives up a role of the caller. Refused for the canceller role: `replaceGuardian` needs
    ///         the old guardian to hold it, so the guardian could stop its replacement by leaving.
    function renounceRole(bytes32 role, address callerConfirmation) public override {
        if (role == CANCELLER_ROLE) revert CancellerCannotRenounce();
        super.renounceRole(role, callerConfirmation);
    }

    function hashReplacement(address oldGuardian, address newGuardian, address[] calldata pools)
        public
        pure
        returns (bytes32)
    {
        return keccak256(abi.encode(oldGuardian, newGuardian, pools));
    }
}
