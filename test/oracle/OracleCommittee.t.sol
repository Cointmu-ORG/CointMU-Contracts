// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IOracleCommittee} from "../../src/interfaces/IOracleCommittee.sol";
import {IStakingPool} from "../../src/interfaces/IStakingPool.sol";
import {OracleCommittee} from "../../src/oracle/OracleCommittee.sol";
import {PoolHarness} from "../utils/PoolHarness.sol";
import {CommitteeFixture} from "./CommitteeFixture.sol";

contract OracleCommitteeTest is CommitteeFixture {
    bytes32 internal constant VALIDATOR_ORDER = keccak256("VALIDATOR_ORDER");

    // ---------------------------------------------------------------------------------------
    // Construction and member sets
    // ---------------------------------------------------------------------------------------

    function test_constructor_setsState() public view {
        assertEq(committee.owner(), owner);
        assertEq(committee.registry(), address(registry));
        assertEq(committee.members(), members);
        assertEq(committee.quorum(), QUORUM);
        assertEq(committee.membersVersion(), 1);
        assertEq(committee.maxMembers(), 16);
    }

    function test_constructor_rejectsZeroOwnerOrRegistry() public {
        vm.expectRevert(IOracleCommittee.ZeroAddress.selector);
        new OracleCommittee(address(0), address(registry), members, QUORUM);
        vm.expectRevert(IOracleCommittee.ZeroAddress.selector);
        new OracleCommittee(owner, address(0), members, QUORUM);
    }

    function test_constructor_checksMembers() public {
        vm.expectRevert(abi.encodeWithSelector(IOracleCommittee.InvalidQuorum.selector, 2, 5));
        new OracleCommittee(owner, address(registry), members, 2);
    }

    function test_setMembers_onlyOwner() public {
        vm.prank(members[0]);
        vm.expectRevert(abi.encodeWithSelector(IOracleCommittee.Unauthorized.selector, members[0]));
        committee.setMembers(members, QUORUM);
    }

    function test_setMembers_invalidQuorum() public {
        vm.startPrank(owner);
        vm.expectRevert(abi.encodeWithSelector(IOracleCommittee.InvalidQuorum.selector, 2, 5));
        committee.setMembers(members, 2);
        vm.expectRevert(abi.encodeWithSelector(IOracleCommittee.InvalidQuorum.selector, 6, 5));
        committee.setMembers(members, 6);
        vm.expectRevert(abi.encodeWithSelector(IOracleCommittee.InvalidQuorum.selector, 1, 0));
        committee.setMembers(new address[](0), 1);
        vm.stopPrank();
    }

    function test_setMembers_rejectsZeroOrDuplicateMember() public {
        address[] memory list = members;
        list[4] = address(0);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(IOracleCommittee.InvalidMember.selector, address(0)));
        committee.setMembers(list, QUORUM);

        list[4] = members[1];
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(IOracleCommittee.InvalidMember.selector, members[1]));
        committee.setMembers(list, QUORUM);
    }

    function test_setMembers_atMostSixteen() public {
        address[] memory list = new address[](17);
        for (uint256 i; i < list.length; ++i) {
            list[i] = makeAddr(string.concat("m", vm.toString(i)));
        }
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(IOracleCommittee.TooManyMembers.selector, 17, 16));
        committee.setMembers(list, 9);
    }

    function test_setMembers_replacesSetAndEmits() public {
        address[] memory list = new address[](3);
        list[0] = members[4];
        list[1] = makeAddr("newcomer");
        list[2] = members[0];
        vm.expectEmit(false, false, false, true, address(committee));
        emit IOracleCommittee.MembersSet(list, 2, 2);
        vm.prank(owner);
        committee.setMembers(list, 2);
        assertEq(committee.members(), list);
        assertEq(committee.quorum(), 2);

        IStakingPool.OracleReport memory r = _report();
        vm.prank(members[1]); // dropped from the set
        vm.expectRevert(abi.encodeWithSelector(IOracleCommittee.Unauthorized.selector, members[1]));
        committee.submitReport(address(pool), r);
        vm.prank(list[1]);
        committee.submitReport(address(pool), r);
    }

    // ---------------------------------------------------------------------------------------
    // Voting and forwarding
    // ---------------------------------------------------------------------------------------

    function test_forwardsOnThirdMatchingVoteNotSecond() public {
        IStakingPool.OracleReport memory r = _report();
        uint64 before = pool.exposed_lastRefSlot();
        _votes(0, 2, r);
        assertEq(pool.exposed_lastRefSlot(), before, "two votes forward nothing");
        assertEq(committee.votes(address(pool), _hash(r)), 2);

        vm.expectEmit(true, true, true, true, address(committee));
        emit IOracleCommittee.ReportVoted(address(pool), r.refSlot, members[2], _hash(r), 3);
        vm.expectEmit(true, true, false, true, address(committee));
        emit IOracleCommittee.ReportForwarded(address(pool), r.refSlot, _hash(r));
        _vote(2, r);
        assertEq(pool.exposed_lastRefSlot(), r.refSlot);
    }

    function test_votesBeyondQuorumForwardNothing() public {
        IStakingPool.OracleReport memory r = _report();
        _votes(0, 3, r);
        _vote(3, r); // the pool would revert StaleReport if this were forwarded again
        assertEq(committee.votes(address(pool), _hash(r)), 4);
        assertTrue(committee.hasVoted(address(pool), r.refSlot, members[3]));
    }

    function test_differentReportsSameSlotNeverMix() public {
        IStakingPool.OracleReport memory a = _report();
        IStakingPool.OracleReport memory b = _report();
        b.finalizeUpToRequestId = 7;
        _votes(0, 2, a);
        _votes(2, 2, b);
        assertEq(committee.votes(address(pool), _hash(a)), 2);
        assertEq(committee.votes(address(pool), _hash(b)), 2);
        assertEq(pool.exposed_lastRefSlot() == a.refSlot, false, "nothing forwarded");

        _vote(4, a);
        assertEq(pool.exposed_lastRefSlot(), a.refSlot);
    }

    function test_alreadyVoted() public {
        IStakingPool.OracleReport memory a = _report();
        IStakingPool.OracleReport memory b = _report();
        b.finalizeUpToRequestId = 7;
        _vote(0, a);
        vm.startPrank(members[0]);
        vm.expectRevert(abi.encodeWithSelector(IOracleCommittee.AlreadyVoted.selector, members[0], pool, a.refSlot));
        committee.submitReport(address(pool), a);
        vm.expectRevert(abi.encodeWithSelector(IOracleCommittee.AlreadyVoted.selector, members[0], pool, a.refSlot));
        committee.submitReport(address(pool), b);
        vm.stopPrank();
    }

    function test_nonMemberUnauthorized() public {
        IStakingPool.OracleReport memory r = _report();
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IOracleCommittee.Unauthorized.selector, alice));
        committee.submitReport(address(pool), r);
    }

    function test_nonRegistryPoolRejected() public {
        PoolHarness stray = new PoolHarness(GENESIS_TIME, SECONDS_PER_SLOT, DEPOSIT_CONTRACT);
        IStakingPool.OracleReport memory r = _report();
        vm.prank(members[0]);
        vm.expectRevert(abi.encodeWithSelector(IOracleCommittee.UnknownPool.selector, address(stray)));
        committee.submitReport(address(stray), r);
    }

    function test_memberChangeVoidsOpenVotes() public {
        IStakingPool.OracleReport memory r = _report();
        _votes(0, 2, r);
        vm.prank(owner);
        committee.setMembers(members, QUORUM);
        assertEq(committee.membersVersion(), 2);
        assertEq(committee.votes(address(pool), _hash(r)), 0);
        assertFalse(committee.hasVoted(address(pool), r.refSlot, members[0]));

        uint64 before = pool.exposed_lastRefSlot();
        _vote(2, r); // would be the third vote if the old ones still counted
        assertEq(pool.exposed_lastRefSlot(), before);
        _votes(0, 2, r); // the same members vote again under the new set
        assertEq(pool.exposed_lastRefSlot(), r.refSlot);
    }

    function test_forwardedCallHitsPoolChecks() public {
        IStakingPool.OracleReport memory r = _report();
        _votes(0, 3, r);
        IStakingPool.OracleReport memory stale = _copy(r);
        stale.refSlot = r.refSlot - 1; // a new ballot, but older than the applied report
        _votes(0, 2, stale);
        vm.prank(members[2]);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.StaleReport.selector, stale.refSlot, r.refSlot));
        committee.submitReport(address(pool), stale);
    }

    function test_heldReportIsAVoteThatSucceeds() public {
        IStakingPool.OracleReport memory r = _report();
        r.clBalanceGwei /= 2; // a loss far above the bound
        _votes(0, 3, r);
        (bytes32 heldHash,,,) = pool.heldReport();
        assertEq(heldHash, _hash(r), "the pool holds it; the committee's vote stands");
    }

    // ---------------------------------------------------------------------------------------
    // Malformed reports (spec 5.3: rejected, never held)
    // ---------------------------------------------------------------------------------------

    /// @dev Two Predeposited validators, ids 0 and 1, and a report listing them out of order.
    function _malformed() internal returns (IStakingPool.OracleReport memory bad) {
        (bytes[] memory pubkeys, bytes[] memory signatures) = _keys(2);
        vm.prank(operator);
        pool.addValidators(pubkeys, signatures);
        pool.exposed_setValidatorStatus(0, IStakingPool.ValidatorStatus.Predeposited);
        pool.exposed_setValidatorStatus(1, IStakingPool.ValidatorStatus.Predeposited);
        bad = _report();
        bad.confirmedValidatorIds = new uint256[](2);
        bad.confirmedValidatorIds[0] = 1;
    }

    function _corrected(IStakingPool.OracleReport memory bad)
        internal
        pure
        returns (IStakingPool.OracleReport memory good)
    {
        good = _copy(bad);
        good.confirmedValidatorIds = new uint256[](2);
        good.confirmedValidatorIds[1] = 1;
    }

    function _keys(uint256 count) internal pure returns (bytes[] memory pubkeys, bytes[] memory signatures) {
        pubkeys = new bytes[](count);
        signatures = new bytes[](count);
        for (uint256 i; i < count; ++i) {
            bytes32 a = keccak256(abi.encode("committee", i));
            pubkeys[i] = abi.encodePacked(a, bytes16(a));
            signatures[i] = abi.encodePacked(a, a, a);
        }
    }

    function test_malformedReport_forwardingVoteReverts() public {
        IStakingPool.OracleReport memory bad = _malformed();
        _votes(0, 2, bad);
        vm.prank(members[2]);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.ReportOutOfBounds.selector, VALIDATOR_ORDER, 0, 1));
        committee.submitReport(address(pool), bad);
        assertEq(committee.votes(address(pool), _hash(bad)), 2, "the reverted vote is not counted");
        assertFalse(committee.hasVoted(address(pool), bad.refSlot, members[2]), "nor spent");
    }

    function test_malformedReport_unvotedMembersForwardCorrectedReportForSameSlot() public {
        IStakingPool.OracleReport memory bad = _malformed();
        _votes(0, 2, bad);
        vm.prank(members[2]);
        vm.expectRevert(abi.encodeWithSelector(IStakingPool.ReportOutOfBounds.selector, VALIDATOR_ORDER, 0, 1));
        committee.submitReport(address(pool), bad);

        IStakingPool.OracleReport memory good = _corrected(bad);
        _votes(2, 3, good); // the third, fourth and fifth member: exactly the quorum
        assertEq(pool.exposed_lastRefSlot(), good.refSlot);
        assertEq(uint8(pool.getValidator(1).status), uint8(IStakingPool.ValidatorStatus.Confirmed));

        vm.prank(members[0]);
        vm.expectRevert(abi.encodeWithSelector(IOracleCommittee.AlreadyVoted.selector, members[0], pool, bad.refSlot));
        committee.submitReport(address(pool), good);
    }

    /// @dev Ruling: votes spent on bad hashes can leave too few members for any report at that
    ///      refSlot. Here two members back one malformed report and two another; the fifth alone
    ///      cannot reach 3. Nothing is stuck: the next refSlot is a new ballot for every member.
    function test_malformedReport_unreachableSlotRecoversAtNextSlot() public {
        IStakingPool.OracleReport memory badA = _malformed();
        IStakingPool.OracleReport memory badB = _copy(badA);
        badB.finalizeUpToRequestId = 9;
        _votes(0, 2, badA);
        _votes(2, 2, badB);
        IStakingPool.OracleReport memory good = _corrected(badA);
        _vote(4, good);
        vm.prank(members[0]);
        vm.expectRevert(abi.encodeWithSelector(IOracleCommittee.AlreadyVoted.selector, members[0], pool, good.refSlot));
        committee.submitReport(address(pool), good);

        vm.warp(block.timestamp + SECONDS_PER_SLOT);
        good.refSlot += 1;
        _votes(0, 3, good);
        assertEq(pool.exposed_lastRefSlot(), good.refSlot);
        assertEq(uint8(pool.getValidator(1).status), uint8(IStakingPool.ValidatorStatus.Confirmed));
    }

    /// @dev Votes have no expiry of their own; the pool's report age limit gives them one.
    function test_quorumVoteOnAnOldReportReverts() public {
        IStakingPool.OracleReport memory r = _report();
        _votes(0, 2, r);
        vm.warp(block.timestamp + 901 * uint256(SECONDS_PER_SLOT));
        vm.prank(members[2]);
        vm.expectRevert(
            abi.encodeWithSelector(
                IStakingPool.ReportOutOfBounds.selector, keccak256("REF_SLOT_TOO_OLD"), r.refSlot, _currentSlot() - 900
            )
        );
        committee.submitReport(address(pool), r);
        assertFalse(committee.hasVoted(address(pool), r.refSlot, members[2]), "vote not spent");
    }
}
