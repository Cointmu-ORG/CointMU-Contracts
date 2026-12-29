// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {ExitLogic} from "../../src/pool/ExitLogic.sol";
import {ParameterLogic} from "../../src/pool/ParameterLogic.sol";
import {PoolConstants} from "../../src/pool/PoolConstants.sol";
import {ReportChecks} from "../../src/pool/ReportChecks.sol";
import {ValidatorLogic} from "../../src/pool/ValidatorLogic.sol";
import {PoolFixture} from "../utils/PoolFixture.sol";

/// @dev The pool's external libraries hold no state and must only run by DELEGATECALL from the
///      pool. A direct CALL to a state-changing function reverts (Solidity's library call
///      protection), even with arguments that would succeed under DELEGATECALL.
contract LibraryCallProtectionTest is PoolFixture {
    function _directAndDelegated(address library_, bytes memory data) internal {
        (bool isDirectOk, bytes memory directData) = library_.call(data);
        assertFalse(isDirectOk, "direct call reverts");
        assertEq(directData.length, 0, "reverted by call protection, not by the function body");

        // Control: the same calldata succeeds when run on the caller's storage.
        (bool isDelegatedOk,) = library_.delegatecall(data);
        assertTrue(isDelegatedOk, "delegatecall runs");
    }

    function test_validatorLogic_directCallReverts() public {
        uint256 slot = uint256(pool.exposed_storageSlot());
        _directAndDelegated(
            address(ValidatorLogic),
            abi.encodeWithSelector(ValidatorLogic.removeValidators.selector, slot, new uint256[](0))
        );
        _directAndDelegated(
            address(ValidatorLogic), abi.encodeWithSelector(ValidatorLogic.predeposit.selector, slot, new uint256[](0))
        );
        _directAndDelegated(
            address(ValidatorLogic),
            abi.encodeWithSelector(ValidatorLogic.stake.selector, slot, new uint256[](0), uint64(31e9))
        );
    }

    function test_exitLogic_directCallReverts() public {
        uint256 slot = uint256(pool.exposed_storageSlot());
        _directAndDelegated(
            address(ExitLogic),
            abi.encodeWithSelector(
                ExitLogic.requestExits.selector, slot, new uint256[](0), 1, true, GENESIS_TIME, SECONDS_PER_SLOT
            )
        );
    }

    function test_reportChecks_directCallReverts() public {
        uint256 slot = uint256(pool.exposed_storageSlot());
        IStakingPool.OracleReport memory r;
        ReportChecks.Assessment memory a;
        _directAndDelegated(
            address(ReportChecks), abi.encodeWithSelector(ReportChecks.applyBounds.selector, slot, r, a, uint256(6))
        );
    }

    function test_parameterLogic_directCallReverts() public {
        uint256 slot = uint256(pool.exposed_storageSlot());
        _directAndDelegated(
            address(ParameterLogic),
            abi.encodeWithSelector(ParameterLogic.set.selector, slot, PoolConstants.PARAM_MIN_DEPOSIT, 2 ether)
        );
    }
}
