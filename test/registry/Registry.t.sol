// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {IStakingPoolRegistry} from "../../src/interfaces/IStakingPoolRegistry.sol";
import {StakingPoolRegistry} from "../../src/registry/StakingPoolRegistry.sol";
import {CommissionSplitter} from "../../src/splitter/CommissionSplitter.sol";
import {PoolHarness} from "../utils/PoolHarness.sol";
import {RegistryFixture} from "../utils/RegistryFixture.sol";

contract RegistryTest is RegistryFixture {
    uint256 internal constant MAX_NAME = 64;
    uint256 internal constant MAX_PAGE = 100;
    address internal constant DEAD = 0x000000000000000000000000000000000000dEaD;

    // ---------------------------------------------------------------------------------------
    // Constructor and views
    // ---------------------------------------------------------------------------------------

    function test_constructor_setsViews() public view {
        assertEq(registry.owner(), owner);
        assertEq(registry.beacon(), address(beacon));
        assertEq(registry.seedAssets(), SEED);
        assertEq(registry.maxPageSize(), MAX_PAGE);
        assertEq(registry.maxNameLength(), MAX_NAME);
        assertEq(registry.poolCount(), 0);
    }

    function test_constructor_deploysBoundSplitter() public view {
        CommissionSplitter splitter = CommissionSplitter(payable(registry.commissionSplitter()));
        assertGt(address(splitter).code.length, 0);
        assertEq(splitter.registry(), address(registry));
        assertEq(splitter.owner(), owner);
        assertEq(splitter.treasury(), treasury);
        assertEq(splitter.operatorShareBps(), 5000);
    }

    function test_constructor_revertsOnZeroSeed() public {
        vm.expectRevert(abi.encodeWithSelector(IStakingPoolRegistry.InvalidSeed.selector, 0, 0));
        new StakingPoolRegistry(owner, address(beacon), 0, _defaults(), treasury);
    }

    function test_constructor_revertsOnZeroAddress() public {
        vm.expectRevert(IStakingPoolRegistry.ZeroAddress.selector);
        new StakingPoolRegistry(address(0), address(beacon), SEED, _defaults(), treasury);
        vm.expectRevert(IStakingPoolRegistry.ZeroAddress.selector);
        new StakingPoolRegistry(owner, address(0), SEED, _defaults(), treasury);
        vm.expectRevert(IStakingPoolRegistry.ZeroAddress.selector);
        new StakingPoolRegistry(owner, address(beacon), SEED, _defaults(), address(0));
    }

    // ---------------------------------------------------------------------------------------
    // createPool
    // ---------------------------------------------------------------------------------------

    function test_createPool_onlyOwner() public {
        vm.deal(alice, SEED);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IStakingPoolRegistry.Unauthorized.selector, alice));
        registry.createPool{value: SEED}(_params());
    }

    function test_createPool_revertsOnWrongSeed() public {
        vm.startPrank(owner);
        vm.expectRevert(abi.encodeWithSelector(IStakingPoolRegistry.InvalidSeed.selector, 0.5 ether, SEED));
        registry.createPool{value: 0.5 ether}(_params());
        vm.expectRevert(abi.encodeWithSelector(IStakingPoolRegistry.InvalidSeed.selector, 2 ether, SEED));
        registry.createPool{value: 2 ether}(_params());
        vm.stopPrank();
    }

    function test_createPool_revertsOnEmptyName() public {
        IStakingPoolRegistry.PoolParams memory p = _params();
        p.name = "";
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(IStakingPoolRegistry.InvalidName.selector, 0, MAX_NAME));
        registry.createPool{value: SEED}(p);
    }

    function test_createPool_revertsOnLongName() public {
        IStakingPoolRegistry.PoolParams memory p = _params();
        p.name = string(new bytes(MAX_NAME + 1));
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(IStakingPoolRegistry.InvalidName.selector, MAX_NAME + 1, MAX_NAME));
        registry.createPool{value: SEED}(p);
    }

    function test_createPool_acceptsMaxLengthName() public {
        IStakingPoolRegistry.PoolParams memory p = _params();
        p.name = string(new bytes(MAX_NAME));
        assertEq(bytes(_createPool(p).name()).length, MAX_NAME);
    }

    function test_createPool_revertsOnZeroRole() public {
        for (uint256 i; i < 3; ++i) {
            IStakingPoolRegistry.PoolParams memory p = _params();
            if (i == 0) p.operator = address(0);
            if (i == 1) p.oracle = address(0);
            if (i == 2) p.guardian = address(0);
            vm.prank(owner);
            vm.expectRevert(IStakingPoolRegistry.ZeroAddress.selector);
            registry.createPool{value: SEED}(p);
        }
    }

    function test_createPool_revertsOnWrongRecipient() public {
        address otherSplitter = address(new CommissionSplitter(owner, address(registry), treasury));
        address[3] memory wrong = [alice, address(0), otherSplitter];
        address expected = registry.commissionSplitter();
        for (uint256 i; i < wrong.length; ++i) {
            IStakingPoolRegistry.PoolParams memory p = _params();
            p.commissionRecipient = wrong[i];
            vm.prank(owner);
            vm.expectRevert(
                abi.encodeWithSelector(IStakingPoolRegistry.InvalidCommissionRecipient.selector, wrong[i], expected)
            );
            registry.createPool{value: SEED}(p);
        }
    }

    function test_createPool_acceptsTheSplitter() public {
        PoolHarness pool = _createPool();
        assertEq(pool.commissionRecipient(), registry.commissionSplitter());
    }

    function test_createPool_revertsAboveCommissionCap() public {
        IStakingPoolRegistry.PoolParams memory p = _params();
        p.commissionBps = 2001;
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(IStakingPoolRegistry.CommissionAboveCap.selector, 2001, 2000));
        registry.createPool{value: SEED}(p);
    }

    function test_createPool_deploysSeedsAndLists() public {
        address expected = vm.computeCreateAddress(address(registry), vm.getNonce(address(registry)));
        vm.expectEmit(address(registry));
        emit IStakingPoolRegistry.PoolCreated(expected, operator, "Registry pool", COMMISSION_BPS, SEED);
        PoolHarness pool = _createPool();

        assertEq(address(pool), expected);
        assertEq(pool.owner(), owner, "pool owner is the registry owner");
        assertEq(pool.registry(), address(registry));
        assertEq(pool.operator(), operator);
        assertEq(pool.commissionRecipient(), recipient);
        assertGt(pool.deadShares(), 0);
        assertEq(pool.sharesOf(DEAD), pool.deadShares());
        assertEq(pool.totalAssets(), SEED);
        assertEq(pool.withdrawalCredentials(), bytes32(abi.encodePacked(bytes1(0x02), bytes11(0), address(pool))));
        assertEq(address(pool).balance, SEED);

        assertTrue(registry.isPool(address(pool)));
        assertEq(registry.poolCount(), 1);
        assertEq(registry.poolAt(0), address(pool));
        IStakingPoolRegistry.PoolInfo memory info = registry.getPool(address(pool));
        assertEq(uint8(info.status), uint8(IStakingPoolRegistry.PoolStatus.Active));
        assertEq(info.createdAt, uint64(block.timestamp));
    }

    function test_createPool_proxyFollowsBeacon() public {
        PoolHarness pool = _createPool();
        bytes32 beaconSlot = 0xa3f0ad74e5423aebfd80d3ef4346578335a9a72aeaee59ff6cb3582b35133d50;
        assertEq(address(uint160(uint256(vm.load(address(pool), beaconSlot)))), address(beacon));
    }

    // ---------------------------------------------------------------------------------------
    // setPoolStatus
    // ---------------------------------------------------------------------------------------

    function test_setPoolStatus_transitions() public {
        address pool = address(_createPool());
        IStakingPoolRegistry.PoolStatus[4] memory path = [
            IStakingPoolRegistry.PoolStatus.Closed,
            IStakingPoolRegistry.PoolStatus.Delisted,
            IStakingPoolRegistry.PoolStatus.Active,
            IStakingPoolRegistry.PoolStatus.Delisted
        ];
        IStakingPoolRegistry.PoolStatus old = IStakingPoolRegistry.PoolStatus.Active;
        for (uint256 i; i < path.length; ++i) {
            vm.expectEmit(address(registry));
            emit IStakingPoolRegistry.PoolStatusChanged(pool, old, path[i]);
            vm.prank(owner);
            registry.setPoolStatus(pool, path[i]);
            assertEq(uint8(registry.getPool(pool).status), uint8(path[i]));
            old = path[i];
        }
        assertTrue(registry.isPool(pool), "a delisted pool is still a registry pool");
    }

    function test_setPoolStatus_revertsOnNone() public {
        address pool = address(_createPool());
        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(IStakingPoolRegistry.InvalidStatus.selector, IStakingPoolRegistry.PoolStatus.None)
        );
        registry.setPoolStatus(pool, IStakingPoolRegistry.PoolStatus.None);
    }

    function test_setPoolStatus_revertsOnUnknownPool() public {
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(IStakingPoolRegistry.UnknownPool.selector, alice));
        registry.setPoolStatus(alice, IStakingPoolRegistry.PoolStatus.Closed);
    }

    function test_setPoolStatus_onlyOwner() public {
        address pool = address(_createPool());
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IStakingPoolRegistry.Unauthorized.selector, alice));
        registry.setPoolStatus(pool, IStakingPoolRegistry.PoolStatus.Closed);
    }

    // ---------------------------------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------------------------------

    function test_getPool_readsLiveFigures() public {
        PoolHarness pool = _createPool();
        vm.prank(alice);
        pool.deposit{value: 10 ether}();
        vm.prank(guardian);
        pool.pauseDeposits();

        IStakingPoolRegistry.PoolInfo memory info = registry.getPool(address(pool));
        assertEq(info.pool, address(pool));
        assertEq(info.name, "Registry pool");
        assertEq(info.operator, operator);
        assertEq(info.commissionBps, COMMISSION_BPS);
        assertEq(info.totalAssets, 11 ether);
        assertEq(info.totalShares, pool.totalShares());
        assertTrue(info.isDepositsPaused);
        assertEq(info.stakedValidators, 0);
    }

    function test_getPool_revertsOnUnknownPool() public {
        vm.expectRevert(abi.encodeWithSelector(IStakingPoolRegistry.UnknownPool.selector, alice));
        registry.getPool(alice);
    }

    function test_getPools_paginates() public {
        address[3] memory pools = [address(_createPool()), address(_createPool()), address(_createPool())];

        (IStakingPoolRegistry.PoolInfo[] memory rows, uint256 total) = registry.getPools(1, 5);
        assertEq(total, 3);
        assertEq(rows.length, 2);
        assertEq(rows[0].pool, pools[1]);
        assertEq(rows[1].pool, pools[2]);

        (rows, total) = registry.getPools(0, 2);
        assertEq(rows.length, 2);
        assertEq(rows[0].pool, pools[0]);

        (rows, total) = registry.getPools(3, 1);
        assertEq(rows.length, 0);
        assertEq(total, 3);

        (rows,) = registry.getPools(0, MAX_PAGE);
        assertEq(rows.length, 3);
    }

    function test_getPools_offsetPastEndIsEmpty() public {
        _createPool();
        (IStakingPoolRegistry.PoolInfo[] memory rows, uint256 total) = registry.getPools(type(uint256).max, MAX_PAGE);
        assertEq(rows.length, 0);
        assertEq(total, 1);
    }

    function test_getPools_revertsAboveMaxPage() public {
        vm.expectRevert(abi.encodeWithSelector(IStakingPoolRegistry.PageLimitTooLarge.selector, MAX_PAGE + 1, MAX_PAGE));
        registry.getPools(0, MAX_PAGE + 1);
    }

    function test_poolsOf_followsLiveOperator() public {
        address other = makeAddr("otherOperator");
        address first = address(_createPool());
        address second = address(_createPool());

        vm.prank(owner);
        IStakingPool(first).setRole(keccak256("OPERATOR"), other);

        address[] memory ofOperator = registry.poolsOf(operator);
        assertEq(ofOperator.length, 1);
        assertEq(ofOperator[0], second);
        address[] memory ofOther = registry.poolsOf(other);
        assertEq(ofOther.length, 1);
        assertEq(ofOther[0], first);
        assertEq(registry.poolsOf(alice).length, 0);
    }
}
