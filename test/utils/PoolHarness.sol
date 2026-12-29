// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IStakingPoolRegistry} from "../../src/interfaces/IStakingPoolRegistry.sol";
import {ReportChecks} from "../../src/pool/ReportChecks.sol";
import {SharePrice} from "../../src/pool/SharePrice.sol";
import {StakingPool} from "../../src/pool/StakingPool.sol";
import {ValidatorState} from "../../src/pool/ValidatorState.sol";
import {PoolDefaults} from "../../src/pool/StakingPoolStorage.sol";

/// @dev Test-only StakingPool with `exposed_*` functions that read and set internal state
///      directly. Unit tests use it; Upgrade.t.sol tests the real StakingPool behind a proxy.
contract PoolHarness is StakingPool {
    constructor(uint64 genesisTime, uint64 secondsPerSlot, address depositContract_)
        StakingPool(genesisTime, secondsPerSlot, depositContract_)
    {}

    // ---------------------------------------------------------------------------------------
    // Exposed internals
    // ---------------------------------------------------------------------------------------

    function exposed_initializePool(
        IStakingPoolRegistry.PoolParams calldata params,
        PoolDefaults calldata defaults,
        address owner_,
        address registry_
    ) external payable {
        _initializePool(params, defaults, owner_, registry_);
    }

    /// @dev submitReport without the validator-list checks (where the per-report id cap lives):
    ///      the reference for one unbounded report. Structural checks and bounds still apply.
    function exposed_submitUncapped(OracleReport calldata report) external {
        ReportChecks.checkStructure(_layout(), report, _currentSlot());
        (bool applies, ReportChecks.Assessment memory a) =
            ReportChecks.applyBounds(_layout(), report, _assess(report), SECONDS_PER_SLOT);
        if (applies) _applyReport(report, a);
    }

    function exposed_storageSlot() external pure returns (bytes32) {
        return STORAGE_SLOT;
    }

    function exposed_costBasis(address account) external view returns (uint256) {
        return _layout().costBasis[account].assets;
    }

    function exposed_bufferedAssets() external view returns (uint256) {
        return _bufferedAssets();
    }

    /// @dev The price limit follows, as if a report had moved the value.
    function exposed_setClBalanceGwei(uint64 gwei_) external {
        SharePrice.setLimit(_layout(), 0, 0, 0); // the price before a loss stays the limit, as in a report
        _layout().clBalanceGwei = gwei_;
        _layout().stakeCap = uint256(gwei_) * 1e9; // all of it counts as stake
        _layout().priceStakeCap = uint256(gwei_) * 1e9;
        if (SharePrice.coversTickets(_layout(), SharePrice.load(_layout()))) SharePrice.setLimit(_layout(), 0, 0, 0);
    }

    function exposed_setDepositedGwei(uint64 totalDeposited, uint64 processed) external {
        _layout().totalDepositedGwei = totalDeposited;
        _layout().clProcessedDepositsGwei = processed;
    }

    function exposed_setDepositsPaused(bool isPaused) external {
        _layout().depositsPaused = isPaused;
    }

    function exposed_setMinDeposit(uint256 value) external {
        _layout().minDeposit = value;
    }

    function exposed_setReportsPaused(bool isPaused) external {
        _layout().reportsPaused = isPaused;
    }

    function exposed_finalizeUpTo(uint256 upToId) external {
        _finalizeUpTo(upToId);
    }

    /// @dev Moves buffered CMU to the CL balance, as if staked and processed.
    /// @dev Counts the validators that hold `amount`: only their stake earns commission (spec 4.2).
    function exposed_moveBufferToCl(uint256 amount) external {
        _layout().accountedBalance -= amount;
        payable(address(0xdead)).transfer(amount); // the CMU leaves the pool, as with a real deposit
        _layout().clBalanceGwei += uint64(amount / 1e9);
        _layout().stakeCap += amount;
        _layout().priceStakeCap += amount;
        _layout().stakedValidators += uint32(Math.ceilDiv(amount, 32 ether));
    }

    function exposed_stakeCap() external view returns (uint256) {
        return _layout().stakeCap;
    }

    function exposed_priceStakeCap() external view returns (uint256) {
        return _layout().priceStakeCap;
    }

    function exposed_setStakedValidators(uint32 count) external {
        _layout().stakedValidators = count;
    }

    function exposed_escrowedShares(address account) external view returns (uint256) {
        return _layout().escrowedShares[account];
    }

    function exposed_pendingWithdrawalAssets() external view returns (uint256) {
        return _layout().pendingWithdrawalAssets;
    }

    function exposed_reservedAssets() external view returns (uint256) {
        return _layout().reservedAssets;
    }

    function exposed_accountedBalance() external view returns (uint256) {
        return _layout().accountedBalance;
    }

    function exposed_setAccountedBalance(uint256 value) external {
        _layout().accountedBalance = value;
        SharePrice.setLimit(_layout(), 0, 0, 0);
    }

    function exposed_mint(address account, uint256 shares) external {
        _mint(account, shares);
    }

    function exposed_setHighWaterMark(uint256 value) external {
        _layout().highWaterMark = value;
    }

    function exposed_sharePriceCeil() external view returns (uint256) {
        return _sharePriceCeil();
    }

    function exposed_setParams(PoolDefaults calldata params) external {
        _layout().params = params;
    }

    function exposed_setCommissionBps(uint16 bps) external {
        _layout().commissionBps = bps;
    }

    function exposed_setCommissionRecipient(address value) external {
        _layout().commissionRecipient = value;
    }

    function exposed_clBalanceGwei() external view returns (uint64) {
        return _layout().clBalanceGwei;
    }

    function exposed_processedDepositsGwei() external view returns (uint64) {
        return _layout().clProcessedDepositsGwei;
    }

    function exposed_lastRefSlot() external view returns (uint64) {
        return _layout().lastRefSlot;
    }

    function exposed_validatorCounts() external view returns (uint32 staked, uint32 pending, uint32 exiting) {
        Layout storage l = _layout();
        return (l.stakedValidators, l.pendingValidators, l.exitingValidators);
    }

    function exposed_setHeld(bytes32 reportHash, uint64 refSlot) external {
        _layout().heldReportHash = reportHash;
        _layout().heldRefSlot = refSlot;
    }

    function exposed_setValidatorStatus(uint256 validatorId, ValidatorStatus status) external {
        ValidatorState.setStatus(_layout(), validatorId, status);
    }

    function exposed_paramsSample() external view returns (uint256 vettedKeyLimit, uint256 bufferTargetBps) {
        return (_layout().params.vettedKeyLimit, _layout().params.bufferTargetBps);
    }

    function exposed_setStakedAt(uint256 validatorId, uint64 time) external {
        _layout().exitClocks[validatorId].stakedAt = time;
    }

    function exposed_setLastPartialSlot(uint256 validatorId, uint64 slot) external {
        _layout().exitClocks[validatorId].lastPartialSlot = slot;
    }

    function exposed_setDrops(uint256 validatorId, uint32 drops) external {
        _layout().exitClocks[validatorId].drops = drops;
    }

    function exposed_minExitAge() external view returns (uint64) {
        return _layout().params.minExitAge;
    }

    function exposed_stakedAt(uint256 validatorId) external view returns (uint64) {
        return _layout().exitClocks[validatorId].stakedAt;
    }

    // ---------------------------------------------------------------------------------------
    // Stubs for modules not built yet
    // ---------------------------------------------------------------------------------------
}
