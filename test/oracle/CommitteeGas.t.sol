// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {console} from "forge-std/Test.sol";
import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {PoolDefaults} from "../../src/pool/StakingPoolStorage.sol";
import {CommitteeFixture} from "./CommitteeFixture.sol";

/// @dev The committee's forwarding vote at the per-report id cap (300) and the finalization cap
///      (30), with a commission mint
///      and the real splitter's hook, calldata included, must stay under half the EIP-7825
///      transaction gas cap (2^24). Named `gasAt` so the coverage job skips it (instrumented
///      bytecode costs more); the build job enforces it.
contract CommitteeGasTest is CommitteeFixture {
    uint256 internal constant TX_GAS_CAP = 1 << 24;
    uint256 internal constant TX_BASE_GAS = 21_000;
    /// @dev EIP-7623: calldata tokens (zero byte 1, non-zero byte 4) cost 4 gas each, with a
    ///      floor of 10 gas per token for the whole transaction.
    uint256 internal constant STANDARD_TOKEN_GAS = 4;
    uint256 internal constant FLOOR_TOKEN_GAS = 10;
    uint256 internal constant CAP = 300;
    /// @dev PoolConstants.MAX_FINALIZATIONS_PER_REPORT; one ticket more is queued.
    uint256 internal constant FINALIZATION_CAP = 30;
    /// @dev 0.01 CMU on the CL a day later: below the rise bound (~0.04 CMU), above the mark.
    uint64 internal constant RISE_GWEI = 1e7;

    function setUp() public virtual override {
        super.setUp();
        PoolDefaults memory d = _defaults();
        d.vettedKeyLimit = uint32(CAP);
        pool.exposed_setParams(d);
        for (uint256 first; first < CAP; first += 100) {
            (bytes[] memory pubkeys, bytes[] memory signatures) = _keys(first);
            vm.prank(operator);
            pool.addValidators(pubkeys, signatures);
        }
        _tickets(FINALIZATION_CAP + 1);
        _votes(0, QUORUM, _report()); // the value report the measured one follows
        vm.warp(block.timestamp + 1 days); // past the frame and past EXIT_REQUEST_TIMEOUT
    }

    function _keys(uint256 salt) internal pure returns (bytes[] memory pubkeys, bytes[] memory signatures) {
        pubkeys = new bytes[](100);
        signatures = new bytes[](100);
        for (uint256 i; i < 100; ++i) {
            bytes32 a = keccak256(abi.encode(salt, i));
            pubkeys[i] = abi.encodePacked(a, bytes16(keccak256(abi.encode(a))));
            signatures[i] = abi.encodePacked(a, keccak256(abi.encode(a, 1)), keccak256(abi.encode(a, 2)));
        }
    }

    /// @dev One ticket per owner, so every finalization touches a cold escrow slot.
    function _tickets(uint256 count) internal {
        for (uint256 i; i < count; ++i) {
            address owner = address(uint160(0x10000 + i));
            vm.deal(owner, 1 ether);
            vm.startPrank(owner);
            pool.deposit{value: 1 ether}();
            pool.requestWithdraw(pool.sharesOf(owner));
            vm.stopPrank();
        }
    }

    function _setStatus(uint256 first, uint256 count, IStakingPool.ValidatorStatus status)
        internal
        returns (uint256[] memory ids)
    {
        ids = new uint256[](count);
        for (uint256 i; i < count; ++i) {
            ids[i] = first + i;
            pool.exposed_setValidatorStatus(first + i, status);
        }
    }

    /// @return total Gas of the whole forwarding transaction: base, calldata, execution.
    function _forwardingVoteGas(IStakingPool.OracleReport memory r) internal returns (uint256 total) {
        r.refSlot = _currentSlot();
        r.clBalanceGwei = pool.exposed_clBalanceGwei() + RISE_GWEI;
        r.clProcessedDepositsGwei = pool.exposed_processedDepositsGwei();
        _votes(0, QUORUM - 1, r);
        uint256 sharesBefore = pool.sharesOf(recipient);

        vm.prank(members[QUORUM - 1]);
        uint256 gasBefore = gasleft();
        committee.submitReport(address(pool), r);
        uint256 execution = gasBefore - gasleft();

        assertEq(pool.exposed_lastRefSlot(), r.refSlot, "forwarded and applied");
        assertGt(pool.sharesOf(recipient), sharesBefore, "commission minted through the splitter");
        uint256 tokens = _calldataTokens(abi.encodeCall(committee.submitReport, (address(pool), r)));
        uint256 standard = STANDARD_TOKEN_GAS * tokens + execution;
        uint256 floor = FLOOR_TOKEN_GAS * tokens;
        total = TX_BASE_GAS + (standard > floor ? standard : floor);
        console.log("execution gas:", execution);
        console.log("calldata tokens:", tokens);
        console.log("transaction gas:", total);
    }

    function _calldataTokens(bytes memory data) internal pure returns (uint256 tokens) {
        for (uint256 i; i < data.length; ++i) {
            tokens += data[i] == 0 ? 1 : 4;
        }
    }

    /// @dev Confirmations are the dearest id (one cold status read, a write, the pubkey for the
    ///      event): the worst case for 300 ids.
    function test_forward_gasAtIdCapConfirmations() public {
        IStakingPool.OracleReport memory r;
        r.confirmedValidatorIds = _setStatus(0, CAP, IStakingPool.ValidatorStatus.Predeposited);
        assertLt(_forwardingVoteGas(r), TX_GAS_CAP / 2);
    }

    /// @dev The worst case: 300 confirmations and the finalization cap, past which the report
    ///      asks for one more ticket.
    function test_forward_gasAtIdCapAndFinalizationCap() public {
        IStakingPool.OracleReport memory r;
        r.confirmedValidatorIds = _setStatus(0, CAP, IStakingPool.ValidatorStatus.Predeposited);
        r.finalizeUpToRequestId = FINALIZATION_CAP + 1;
        assertLt(_forwardingVoteGas(r), TX_GAS_CAP / 2);
        assertEq(pool.lastFinalizedRequestId(), FINALIZATION_CAP, "stopped at the cap");
    }

    function test_forward_gasAtIdCapAllFourLists() public {
        IStakingPool.OracleReport memory r;
        r.confirmedValidatorIds = _setStatus(0, 75, IStakingPool.ValidatorStatus.Predeposited);
        r.invalidValidatorIds = _setStatus(75, 75, IStakingPool.ValidatorStatus.Predeposited);
        r.exitedValidatorIds = _setStatus(150, 75, IStakingPool.ValidatorStatus.Staked);
        r.droppedExitValidatorIds = _setStatus(225, 75, IStakingPool.ValidatorStatus.ExitRequested);
        vm.warp(block.timestamp + 1 days); // the drops must be EXIT_REQUEST_TIMEOUT old
        assertLt(_forwardingVoteGas(r), TX_GAS_CAP / 2);
    }
}
