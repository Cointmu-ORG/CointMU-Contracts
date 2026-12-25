// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {StakingPoolV2Mock} from "../mocks/StakingPoolV2Mock.sol";
import {ScenarioBase} from "./Base.t.sol";

contract GovernanceScenarioTest is ScenarioBase {
    bytes32 internal constant MIN_DEPOSIT = keccak256("MIN_DEPOSIT");

    function _setMinDeposit(uint256 value) internal pure returns (bytes memory) {
        return abi.encodeCall(IStakingPool.setParameter, (MIN_DEPOSIT, value));
    }

    function test_parameterChange_executesOnlyAfterSevenDays() public {
        bytes memory data = _setMinDeposit(2 ether);
        bytes32 id = _schedule(address(pool), 0, data);

        vm.warp(block.timestamp + TIMELOCK_DELAY - 1);
        vm.prank(proposer);
        vm.expectRevert(
            abi.encodeWithSelector(
                TimelockController.TimelockUnexpectedOperationState.selector,
                id,
                bytes32(1 << uint8(TimelockController.OperationState.Ready))
            )
        );
        d.timelock.execute(address(pool), 0, data, bytes32(0), bytes32(salt));

        vm.warp(block.timestamp + 1);
        _execute(address(pool), 0, data);
        assertEq(pool.minDeposit(), 2 ether);
    }

    function test_ownerCallsOnlyThroughTheTimelock() public {
        vm.prank(proposer);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.Unauthorized.selector, proposer));
        pool.setParameter(MIN_DEPOSIT, 2 ether);
    }

    function test_guardianCancelsAScheduledOperation() public {
        bytes memory data = _setMinDeposit(2 ether);
        bytes32 id = _schedule(address(pool), 0, data);
        vm.prank(guardian);
        d.timelock.cancel(id);

        vm.warp(block.timestamp + TIMELOCK_DELAY);
        vm.prank(proposer);
        vm.expectRevert(
            abi.encodeWithSelector(
                TimelockController.TimelockUnexpectedOperationState.selector,
                id,
                bytes32(1 << uint8(TimelockController.OperationState.Ready))
            )
        );
        d.timelock.execute(address(pool), 0, data, bytes32(0), bytes32(salt));
        assertEq(pool.minDeposit(), 1 ether);
    }

    function test_guardianCannotPropose() public {
        bytes memory data = _setMinDeposit(2 ether);
        vm.startPrank(guardian);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, guardian, d.timelock.PROPOSER_ROLE()
            )
        );
        d.timelock.schedule(address(pool), 0, data, bytes32(0), bytes32(0), TIMELOCK_DELAY);
        vm.stopPrank();
    }

    function test_guardianPausesAtOnceButCannotUnpause() public {
        vm.startPrank(guardian);
        pool.pauseDeposits();
        pool.pauseReports();
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.Unauthorized.selector, guardian));
        pool.unpauseDeposits();
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.Unauthorized.selector, guardian));
        pool.unpauseReports();
        vm.stopPrank();
        assertTrue(pool.depositsPaused());

        _governance(address(pool), 0, abi.encodeCall(IStakingPool.unpauseDeposits, ()));
        assertFalse(pool.depositsPaused());
    }

    function test_upgradeThroughTheTimelockReachesEveryPool() public {
        IStakingPool second = _createPool("Second pool", makeAddr("secondOperator"));
        _stakedPool(pool, operator);
        uint256 assets = pool.totalAssets();
        address v2 = address(new StakingPoolV2Mock(GENESIS_TIME, SECONDS_PER_SLOT, DEPOSIT_CONTRACT));

        vm.prank(proposer);
        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", proposer));
        d.beacon.upgradeTo(v2);

        _governance(address(d.beacon), 0, abi.encodeCall(UpgradeableBeacon.upgradeTo, (v2)));
        assertEq(StakingPoolV2Mock(address(pool)).version(), 2);
        assertEq(StakingPoolV2Mock(address(second)).version(), 2);
        assertEq(pool.totalAssets(), assets, "state kept");
        assertEq(second.name(), "Second pool");
    }
}
