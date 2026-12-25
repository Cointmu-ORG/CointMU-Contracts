// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {PoolDefaults} from "../../src/pool/StakingPoolStorage.sol";
import {PoolFixture} from "../utils/PoolFixture.sol";
import {PoolHarness} from "../utils/PoolHarness.sol";

/// @dev Spec 5.3: at most 300 validator ids per report, all four lists together; larger batches
///      are split into a value report and continuations.
contract ReportIdCapTest is PoolFixture {
    bytes32 internal constant VALIDATOR_COUNT = keccak256("VALIDATOR_COUNT");
    uint256 internal constant CAP = 300;
    uint256 internal constant KEYS = 1500;
    uint64 internal constant FRAME = 7200;
    /// @dev 0.01 CMU on the CL: below the rise bound over one frame (~0.02 CMU), above the mark.
    uint64 internal constant RISE_GWEI = 1e7;

    /// @dev Same setup as `pool`; takes the one unbounded report.
    PoolHarness internal unbounded;
    uint64 internal opened;

    function setUp() public override {
        super.setUp();
        unbounded = new PoolHarness(GENESIS_TIME, SECONDS_PER_SLOT, DEPOSIT_CONTRACT);
        unbounded.exposed_initializePool{value: SEED}(_params(), _defaults(), owner, registry);
        PoolHarness split = pool;
        _prepare(split);
        _prepare(unbounded);
        pool = split;

        vm.warp(block.timestamp + 1 days);
        opened = _currentSlot();
        _submitTo(split, _plainReport(split));
        _submitTo(unbounded, _plainReport(unbounded));
    }

    function _prepare(PoolHarness p) internal {
        pool = p;
        PoolDefaults memory d = _defaults();
        d.vettedKeyLimit = uint32(KEYS);
        p.exposed_setParams(d);
        for (uint256 first; first < KEYS; first += 100) {
            (bytes[] memory pubkeys, bytes[] memory signatures) = _keys(100, first);
            vm.prank(operator);
            p.addValidators(pubkeys, signatures);
            for (uint256 id = first; id < first + 100; ++id) {
                p.exposed_setValidatorStatus(id, IStakingPool.ValidatorStatus.Predeposited);
            }
        }
        _deposit(alice, 100 ether);
        p.exposed_moveBufferToCl(96 ether);
    }

    function _plainReport(PoolHarness p) internal view returns (IStakingPool.OracleReport memory r) {
        r.refSlot = _currentSlot();
        r.clBalanceGwei = p.exposed_clBalanceGwei();
        r.clProcessedDepositsGwei = p.exposed_processedDepositsGwei();
    }

    function _submitTo(PoolHarness p, IStakingPool.OracleReport memory r) internal {
        vm.prank(oracle);
        p.submitReport(r);
    }

    function _warpToSlot(uint64 slot) internal {
        vm.warp(GENESIS_TIME + uint256(slot) * SECONDS_PER_SLOT);
    }

    // ---------------------------------------------------------------------------------------
    // The cap
    // ---------------------------------------------------------------------------------------

    function test_cap_301IdsRejected() public {
        _warpToSlot(opened + FRAME);
        IStakingPool.OracleReport memory r = _plainReport(pool);
        r.confirmedValidatorIds = _ids(0, 151);
        r.invalidValidatorIds = _ids(151, 150);
        vm.prank(oracle);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.ReportOutOfBounds.selector, VALIDATOR_COUNT, 301, CAP));
        pool.submitReport(r);
    }

    function test_cap_countedBeforeOrderChecks() public {
        _warpToSlot(opened + FRAME);
        IStakingPool.OracleReport memory r = _plainReport(pool);
        r.exitedValidatorIds = new uint256[](CAP + 1); // all zero: unsorted and wrong status too
        vm.prank(oracle);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.ReportOutOfBounds.selector, VALIDATOR_COUNT, 301, CAP));
        pool.submitReport(r);
    }

    function test_cap_300IdsAccepted() public {
        _warpToSlot(opened + FRAME);
        IStakingPool.OracleReport memory r = _plainReport(pool);
        r.confirmedValidatorIds = _ids(0, 150);
        r.invalidValidatorIds = _ids(150, 150);
        _submitTo(pool, r);
        assertEq(uint8(pool.getValidator(299).status), uint8(IStakingPool.ValidatorStatus.Invalid));
    }

    // ---------------------------------------------------------------------------------------
    // 1 500 confirmations: five reports give the state of one unbounded report
    // ---------------------------------------------------------------------------------------

    function test_split_fiveReportsMatchOneUnboundedReport() public {
        _warpToSlot(opened + FRAME);
        IStakingPool.OracleReport memory whole = _plainReport(unbounded);
        whole.clBalanceGwei += RISE_GWEI;
        whole.confirmedValidatorIds = _ids(0, KEYS);
        unbounded.exposed_submitUncapped(whole);
        uint256 unboundedCommission = splitter.lastShares();
        assertGt(unboundedCommission, 0, "the rise mints commission");

        IStakingPool.OracleReport memory opener = _plainReport(pool);
        opener.clBalanceGwei += RISE_GWEI;
        opener.confirmedValidatorIds = _ids(0, CAP);
        _submitTo(pool, opener);
        assertEq(splitter.lastShares(), unboundedCommission, "same commission, minted once");
        uint256 calls = splitter.calls();
        for (uint256 i = 1; i < KEYS / CAP; ++i) {
            _warpToSlot(opener.refSlot + uint64(i));
            IStakingPool.OracleReport memory next = _plainReport(pool);
            next.confirmedValidatorIds = _ids(i * CAP, CAP);
            _submitTo(pool, next);
        }
        assertEq(splitter.calls(), calls, "continuations call no hook");

        assertEq(pool.totalShares(), unbounded.totalShares(), "totalShares");
        assertEq(pool.totalAssets(), unbounded.totalAssets(), "totalAssets");
        assertEq(pool.highWaterMark(), unbounded.highWaterMark(), "high-water mark");
        assertEq(pool.sharesOf(recipient), unbounded.sharesOf(recipient), "commission shares");
        assertEq(pool.sharesOf(alice), unbounded.sharesOf(alice), "user shares");
        (uint32 staked, uint32 pending, uint32 exiting) = pool.exposed_validatorCounts();
        (uint32 unbStaked, uint32 unbPending, uint32 unbExiting) = unbounded.exposed_validatorCounts();
        assertEq(abi.encode(staked, pending, exiting), abi.encode(unbStaked, unbPending, unbExiting), "counters");
        for (uint256 id; id < KEYS; ++id) {
            assertEq(uint8(pool.getValidator(id).status), uint8(IStakingPool.ValidatorStatus.Confirmed));
        }
    }
}
