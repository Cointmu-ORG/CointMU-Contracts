// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IStakingPoolRegistry} from "../../src/interfaces/IStakingPoolRegistry.sol";
import {PoolReports} from "../../src/pool/PoolReports.sol";
import {PoolDefaults, StakingPoolStorage} from "../../src/pool/StakingPoolStorage.sol";

/// @dev Test-only concrete pool over the modules built so far. `exposed_*` functions set state
///      that later modules own. Functions of modules not built yet revert with NotBuiltYet; each
///      task deletes the stubs it implements, and Task 7 replaces this harness with StakingPool.
contract PoolHarness is PoolReports {
    error NotBuiltYet();

    constructor(uint64 genesisTime, uint64 secondsPerSlot) StakingPoolStorage(genesisTime, secondsPerSlot) {}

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

    function exposed_storageSlot() external pure returns (bytes32) {
        return STORAGE_SLOT;
    }

    function exposed_costBasis(address account) external view returns (uint256) {
        return _layout().costBasis[account];
    }

    function exposed_bufferedAssets() external view returns (uint256) {
        return _bufferedAssets();
    }

    function exposed_setClBalanceGwei(uint64 gwei_) external {
        _layout().clBalanceGwei = gwei_;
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
    function exposed_moveBufferToCl(uint256 amount) external {
        _layout().accountedBalance -= amount;
        _layout().clBalanceGwei += uint64(amount / 1e9);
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

    // Validator hooks: no validators before Task 5.
    function _checkValidatorUpdates(OracleReport calldata) internal pure override {}

    function _applyValidatorUpdates(OracleReport calldata) internal override {}

    // ---------------------------------------------------------------------------------------
    // Stubs for modules not built yet
    // ---------------------------------------------------------------------------------------

    function addValidators(bytes[] calldata, bytes[] calldata) external pure {
        revert NotBuiltYet();
    }

    function removeValidators(uint256[] calldata) external pure {
        revert NotBuiltYet();
    }

    function predeposit(uint256[] calldata) external pure {
        revert NotBuiltYet();
    }

    function stake(uint256[] calldata) external pure {
        revert NotBuiltYet();
    }

    function requestValidatorExits(uint256[] calldata, uint256) external payable {
        revert NotBuiltYet();
    }

    function requestPartialWithdrawal(uint256, uint64, uint256) external payable {
        revert NotBuiltYet();
    }

    function proposeCommission(uint16) external pure {
        revert NotBuiltYet();
    }

    function applyCommission() external pure {
        revert NotBuiltYet();
    }

    function triggerForcedExits(uint256, uint256) external payable {
        revert NotBuiltYet();
    }

    function pauseDeposits() external pure {
        revert NotBuiltYet();
    }

    function unpauseDeposits() external pure {
        revert NotBuiltYet();
    }

    function pauseReports() external pure {
        revert NotBuiltYet();
    }

    function unpauseReports() external pure {
        revert NotBuiltYet();
    }

    function cancelCommission() external pure {
        revert NotBuiltYet();
    }

    function setCommissionRecipient(address) external pure {
        revert NotBuiltYet();
    }

    function setRole(bytes32, address) external pure {
        revert NotBuiltYet();
    }

    function setParameter(bytes32, uint256) external pure {
        revert NotBuiltYet();
    }

    function poolSummary() external pure returns (PoolSummary memory) {
        revert NotBuiltYet();
    }

    function positionOf(address) external pure returns (Position memory) {
        revert NotBuiltYet();
    }

    function forcedExitEligibleAt() external pure returns (uint64) {
        revert NotBuiltYet();
    }

    function forcedExitDelay() external pure returns (uint64) {
        revert NotBuiltYet();
    }

    function forcedExitCount() external pure returns (uint256) {
        revert NotBuiltYet();
    }

    function exitRequestFee() external pure returns (uint256) {
        revert NotBuiltYet();
    }

    function withdrawalCredentials() external pure returns (bytes32) {
        revert NotBuiltYet();
    }

    function stakePerValidatorGwei() external pure returns (uint64) {
        revert NotBuiltYet();
    }

    function validatorCount() external pure returns (uint256) {
        revert NotBuiltYet();
    }

    function getValidator(uint256) external pure returns (Validator memory) {
        revert NotBuiltYet();
    }

    function getValidators(uint256, uint256) external pure returns (Validator[] memory) {
        revert NotBuiltYet();
    }

    function name() external pure returns (string memory) {
        revert NotBuiltYet();
    }

    function commissionBps() external pure returns (uint16) {
        revert NotBuiltYet();
    }

    function maxCommissionBps() external pure returns (uint16) {
        revert NotBuiltYet();
    }

    function commissionTimelock() external pure returns (uint64) {
        revert NotBuiltYet();
    }

    function pendingCommission() external pure returns (uint16, uint64) {
        revert NotBuiltYet();
    }

    function commissionRecipient() external pure returns (address) {
        revert NotBuiltYet();
    }

    function owner() external pure returns (address) {
        revert NotBuiltYet();
    }

    function operator() external pure returns (address) {
        revert NotBuiltYet();
    }

    function oracle() external pure returns (address) {
        revert NotBuiltYet();
    }

    function guardian() external pure returns (address) {
        revert NotBuiltYet();
    }

    function depositsPaused() external pure returns (bool) {
        revert NotBuiltYet();
    }

    function reportsPaused() external pure returns (bool) {
        revert NotBuiltYet();
    }

    function registry() external pure returns (address) {
        revert NotBuiltYet();
    }
}
