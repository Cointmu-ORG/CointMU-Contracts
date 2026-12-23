// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IStakingPool} from "../interfaces/IStakingPool.sol";
import {ParameterLogic} from "./ParameterLogic.sol";
import {PoolConstants} from "./PoolConstants.sol";
import {PoolExits} from "./PoolExits.sol";

/// @title PoolGovernance
/// @notice Pauses, roles, parameters and the commission timelock (spec 3, 9, 12; D2, D13).
abstract contract PoolGovernance is PoolExits {
    /// @inheritdoc IStakingPool
    function pauseDeposits() external {
        _onlyGuardianOrOwner();
        _layout().depositsPaused = true;
        emit DepositsPausedSet(msg.sender, true);
    }

    /// @inheritdoc IStakingPool
    function unpauseDeposits() external {
        _onlyOwner();
        _layout().depositsPaused = false;
        emit DepositsPausedSet(msg.sender, false);
    }

    /// @inheritdoc IStakingPool
    function pauseReports() external {
        _onlyGuardianOrOwner();
        _layout().reportsPaused = true;
        emit ReportsPausedSet(msg.sender, true);
    }

    /// @inheritdoc IStakingPool
    function unpauseReports() external {
        _onlyOwner();
        _layout().reportsPaused = false;
        emit ReportsPausedSet(msg.sender, false);
    }

    /// @inheritdoc IStakingPool
    function setRole(bytes32 role, address account) external {
        _onlyOwner();
        if (account == address(0)) revert ZeroAddress();
        Layout storage l = _layout();
        address old = address(0);
        if (role == PoolConstants.ROLE_OPERATOR) (old, l.operator) = (l.operator, account);
        else if (role == PoolConstants.ROLE_ORACLE) (old, l.oracle) = (l.oracle, account);
        else if (role == PoolConstants.ROLE_GUARDIAN) (old, l.guardian) = (l.guardian, account);
        else revert UnknownParameter(role);
        emit RoleChanged(role, old, account);
    }

    /// @inheritdoc IStakingPool
    function setCommissionRecipient(address recipient) external {
        _onlyOwner();
        if (recipient == address(0)) revert ZeroAddress();
        Layout storage l = _layout();
        emit CommissionRecipientChanged(l.commissionRecipient, recipient);
        l.commissionRecipient = recipient;
    }

    /// @inheritdoc IStakingPool
    function setParameter(bytes32 parameter, uint256 value) external {
        _onlyOwner();
        uint256 old = ParameterLogic.set(_layout(), parameter, value);
        emit ParameterChanged(parameter, old, value);
    }

    /// @inheritdoc IStakingPool
    function proposeCommission(uint16 newBps) external {
        _onlyOperator();
        if (newBps > PoolConstants.MAX_COMMISSION_BPS) {
            revert CommissionAboveCap(newBps, PoolConstants.MAX_COMMISSION_BPS);
        }
        Layout storage l = _layout();
        if (newBps <= l.commissionBps) {
            // A decrease applies at once and replaces any pending increase (D2).
            _setCommission(l, newBps);
            return;
        }
        uint64 eta = uint64(block.timestamp) + l.params.commissionTimelock;
        l.pendingCommissionBps = newBps;
        l.pendingCommissionEta = eta;
        emit CommissionChangeProposed(newBps, eta);
    }

    /// @inheritdoc IStakingPool
    function applyCommission() external {
        Layout storage l = _layout();
        uint64 eta = l.pendingCommissionEta;
        if (eta == 0) revert NoPendingCommission();
        // slither-disable-next-line timestamp (triaged in docs/static-analysis.md)
        if (block.timestamp < eta) revert CommissionTimelockActive(eta);
        _setCommission(l, l.pendingCommissionBps);
    }

    /// @inheritdoc IStakingPool
    function cancelCommission() external {
        _onlyOwner();
        Layout storage l = _layout();
        if (l.pendingCommissionEta == 0) revert NoPendingCommission();
        emit CommissionChangeCancelled(l.pendingCommissionBps);
        l.pendingCommissionBps = 0;
        l.pendingCommissionEta = 0;
    }

    function _onlyOwner() internal view {
        if (msg.sender != _layout().owner) revert Unauthorized(msg.sender);
    }

    function _setCommission(Layout storage l, uint16 newBps) private {
        emit CommissionChanged(l.commissionBps, newBps);
        l.commissionBps = newBps;
        l.pendingCommissionBps = 0;
        l.pendingCommissionEta = 0;
    }
}
