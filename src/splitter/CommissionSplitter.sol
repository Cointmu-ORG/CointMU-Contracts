// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {ICommissionSplitter} from "../interfaces/ICommissionSplitter.sol";
import {IStakingPool} from "../interfaces/IStakingPool.sol";
import {IStakingPoolRegistry} from "../interfaces/IStakingPoolRegistry.sol";

/// @title CommissionSplitter
/// @notice Commission recipient of every registry pool (D9, spec 9.1). Attributes each report's
///         commission shares at once, per report, to the operator and the treasury of that
///         moment; payees redeem through the pool's queue and pull their CMU with `release`.
/// @dev UNAUDITED. The only contracts it calls are registry pools (checked with
///      `registry.isPool`) and, in `release`, the payee.
contract CommissionSplitter is ICommissionSplitter {
    uint16 internal constant MAX_SHARE_BPS = 10_000;
    uint16 internal constant DEFAULT_OPERATOR_SHARE_BPS = 5000;

    address public immutable owner;
    address public immutable registry;

    uint16 public operatorShareBps = DEFAULT_OPERATOR_SHARE_BPS;
    address public treasury;

    mapping(address pool => mapping(address payee => uint256)) public commissionShares;
    mapping(address payee => uint256) public releasable;
    /// @dev The payee each of the splitter's withdrawal requests was opened for.
    mapping(address pool => mapping(uint256 requestId => address payee)) internal _requestPayee;

    /// @dev The pool whose `claim` runs inside `claimRedeem`; the only accepted CMU sender.
    address internal transient _claimingPool;

    /// @param owner_ The governance timelock (D4, D9).
    /// @param registry_ The registry whose pools this splitter accepts.
    /// @param treasury_ The team treasury (a 2-of-3 Safe of the maintainers).
    constructor(address owner_, address registry_, address treasury_) {
        if (owner_ == address(0) || registry_ == address(0) || treasury_ == address(0)) revert ZeroAddress();
        owner = owner_;
        registry = registry_;
        treasury = treasury_;
    }

    /// @notice Accepts CMU only from the pool whose claim `claimRedeem` is running.
    receive() external payable {
        if (msg.sender != _claimingPool) revert Unauthorized(msg.sender);
    }

    // ---------------------------------------------------------------------------------------
    // Pools
    // ---------------------------------------------------------------------------------------

    /// @inheritdoc ICommissionSplitter
    function onCommissionMinted(address operator, uint256 shares) external {
        _checkPool(msg.sender);
        uint16 bps = operatorShareBps;
        address treasury_ = treasury;
        uint256 operatorShares = shares * bps / MAX_SHARE_BPS;
        uint256 treasuryShares = shares - operatorShares;
        commissionShares[msg.sender][operator] += operatorShares;
        commissionShares[msg.sender][treasury_] += treasuryShares;
        emit CommissionAttributed(msg.sender, operator, treasury_, bps, operatorShares, treasuryShares);
    }

    // ---------------------------------------------------------------------------------------
    // Redemption: the payee starts it, anyone may finish it
    // ---------------------------------------------------------------------------------------

    /// @inheritdoc ICommissionSplitter
    function requestRedeem(address pool, address payee) external returns (uint256 requestId, uint256 shares) {
        _checkPool(pool);
        if (msg.sender != payee) revert Unauthorized(msg.sender);
        shares = commissionShares[pool][payee];
        commissionShares[pool][payee] = 0;
        requestId = IStakingPool(pool).requestWithdraw(shares);
        // slither-disable-next-line reentrancy-benign (triaged in docs/static-analysis.md)
        _requestPayee[pool][requestId] = payee;
        // slither-disable-next-line reentrancy-events (triaged in docs/static-analysis.md)
        emit CommissionRedeemRequested(pool, payee, requestId, shares);
    }

    /// @inheritdoc ICommissionSplitter
    function claimRedeem(address pool, uint256 requestId) external returns (address payee, uint256 assets) {
        _checkPool(pool);
        payee = _requestPayee[pool][requestId];
        // slither-disable-next-line missing-zero-check (triaged in docs/static-analysis.md)
        _claimingPool = pool;
        assets = IStakingPool(pool).claim(requestId);
        _claimingPool = address(0);
        // slither-disable-next-line reentrancy-benign (triaged in docs/static-analysis.md)
        releasable[payee] += assets;
        // slither-disable-next-line reentrancy-events (triaged in docs/static-analysis.md)
        emit CommissionRedeemed(pool, requestId, payee, assets);
    }

    /// @inheritdoc ICommissionSplitter
    function release(address payee) external returns (uint256 assets) {
        assets = releasable[payee];
        if (assets == 0) revert NothingToRelease(payee);
        releasable[payee] = 0;
        emit Released(payee, assets);
        // Pays only the payee its own credit (pull payment, spec 9.1); effects are done first.
        // slither-disable-next-line arbitrary-send-eth,missing-zero-check (triaged in docs/static-analysis.md)
        (bool success,) = payee.call{value: assets}("");
        if (!success) revert TransferFailed(payee, assets);
    }

    // ---------------------------------------------------------------------------------------
    // Owner
    // ---------------------------------------------------------------------------------------

    /// @inheritdoc ICommissionSplitter
    function setOperatorShareBps(uint16 bps) external {
        _onlyOwner();
        if (bps > MAX_SHARE_BPS) revert InvalidShareBps(bps, MAX_SHARE_BPS);
        emit OperatorShareChanged(operatorShareBps, bps);
        operatorShareBps = bps;
    }

    /// @inheritdoc ICommissionSplitter
    function setTreasury(address newTreasury) external {
        _onlyOwner();
        if (newTreasury == address(0)) revert ZeroAddress();
        emit TreasuryChanged(treasury, newTreasury);
        treasury = newTreasury;
    }

    // ---------------------------------------------------------------------------------------
    // Internal
    // ---------------------------------------------------------------------------------------

    function _onlyOwner() internal view {
        if (msg.sender != owner) revert Unauthorized(msg.sender);
    }

    function _checkPool(address pool) internal view {
        if (!IStakingPoolRegistry(registry).isPool(pool)) revert UnknownPool(pool);
    }
}
