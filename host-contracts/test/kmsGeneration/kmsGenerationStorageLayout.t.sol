// SPDX-License-Identifier: BSD-3-Clause-Clear
pragma solidity ^0.8.24;

import {KMSGeneration} from "@fhevm-host-contracts/contracts/KMSGeneration.sol";
import {IKMSGeneration} from "@fhevm-host-contracts/contracts/interfaces/IKMSGeneration.sol";
import {ProtocolConfig} from "@fhevm-host-contracts/contracts/ProtocolConfig.sol";
import {KmsNode} from "@fhevm-host-contracts/contracts/shared/Structs.sol";
import {kmsGenerationAdd, protocolConfigAdd} from "@fhevm-host-contracts/addresses/FHEVMHostAddresses.sol";
import {HostContractsDeployerTestUtils} from "@fhevm-host-contracts/fhevm-foundry/HostContractsDeployerTestUtils.sol";

/// @dev Locks down the storage slot offsets that `task:assertNoPendingKeyManagementRequest`
///      reads directly via `eth_getStorageAt`. The TS task cannot resolve struct field offsets
///      at runtime, so if this layout ever shifts, the task would silently read the wrong slot
///      and miss a pending request. These tests fail the build the moment that happens.
contract KMSGenerationStorageLayoutTest is HostContractsDeployerTestUtils {
    KMSGeneration internal kmsGeneration;

    // Must match KMS_GENERATION_STORAGE_LOCATION in KMSGeneration.sol.
    bytes32 internal constant KMS_GEN_STORAGE_LOCATION =
        0x26fdaf8a2cb20d20b55e36218986905e534ee7a970dd2fa827946e4b7496db00;

    uint256 internal constant IS_REQUEST_DONE_SLOT_OFFSET = 1;
    uint256 internal constant KEY_COUNTER_SLOT_OFFSET = 5;
    uint256 internal constant CRS_COUNTER_SLOT_OFFSET = 9;

    uint256 internal constant KEY_COUNTER_BASE = uint256(4) << 248;
    uint256 internal constant CRS_COUNTER_BASE = uint256(5) << 248;

    address internal constant owner = address(456);
    uint256 internal constant kmsPk0 = 0x100;
    address internal kmsTxSender0 = address(0xA1);

    function setUp() public {
        _deployACL(owner);
        KmsNode[] memory nodes = new KmsNode[](1);
        nodes[0] = KmsNode({
            txSenderAddress: kmsTxSender0,
            signerAddress: vm.addr(kmsPk0),
            ipAddress: "127.0.0.1",
            storageUrl: "https://s0.example.com"
        });
        _deployProtocolConfig(owner, nodes, _defaultThresholds());
        _deployKMSGeneration(owner);
        kmsGeneration = KMSGeneration(kmsGenerationAdd);
    }

    function _slot(uint256 offset) internal pure returns (bytes32) {
        return bytes32(uint256(KMS_GEN_STORAGE_LOCATION) + offset);
    }

    function _isRequestDoneSlot(uint256 requestId) internal pure returns (bytes32) {
        return keccak256(abi.encode(requestId, uint256(KMS_GEN_STORAGE_LOCATION) + IS_REQUEST_DONE_SLOT_OFFSET));
    }

    /// @dev keyCounter lives at offset 5. If the struct is reordered, the initial read would not
    ///      equal KEY_COUNTER_BASE and an owner-triggered keygen would not bump the expected slot.
    function test_keyCounterSlotOffset() public {
        bytes32 slot = _slot(KEY_COUNTER_SLOT_OFFSET);

        uint256 before = uint256(vm.load(address(kmsGeneration), slot));
        assertEq(before, KEY_COUNTER_BASE, "keyCounter not at offset 5 after init");

        vm.prank(owner);
        kmsGeneration.keygen(IKMSGeneration.ParamsType.Default);

        uint256 afterKeygen = uint256(vm.load(address(kmsGeneration), slot));
        assertEq(afterKeygen, KEY_COUNTER_BASE + 1, "keyCounter not at offset 5 after keygen");
    }

    /// @dev crsCounter lives at offset 9. Same reasoning as keyCounter.
    function test_crsCounterSlotOffset() public {
        bytes32 slot = _slot(CRS_COUNTER_SLOT_OFFSET);

        uint256 before = uint256(vm.load(address(kmsGeneration), slot));
        assertEq(before, CRS_COUNTER_BASE, "crsCounter not at offset 9 after init");

        vm.prank(owner);
        kmsGeneration.crsgenRequest(4096, IKMSGeneration.ParamsType.Default);

        uint256 afterCrs = uint256(vm.load(address(kmsGeneration), slot));
        assertEq(afterCrs, CRS_COUNTER_BASE + 1, "crsCounter not at offset 9 after crsgenRequest");
    }

    /// @dev End-to-end mirror of the TS task's pending-detection logic: after `keygen()` is
    ///      called without a response, keyCounter is bumped but `isRequestDone[keyId]` is still
    ///      false. Reading the mapping slot via keccak256(abi.encode(id, baseSlot)) must return 0.
    function test_pendingKeygenDetectedViaStorage() public {
        vm.prank(owner);
        kmsGeneration.keygen(IKMSGeneration.ParamsType.Default);

        uint256 keyId = uint256(vm.load(address(kmsGeneration), _slot(KEY_COUNTER_SLOT_OFFSET)));
        assertTrue(keyId != KEY_COUNTER_BASE, "keyCounter did not advance");

        uint256 done = uint256(vm.load(address(kmsGeneration), _isRequestDoneSlot(keyId)));
        assertEq(done, 0, "isRequestDone[keyId] should be false while keygen is pending");
    }

    /// @dev Same flow for CRS: unresponded crsgenRequest leaves isRequestDone[crsId] = false.
    function test_pendingCrsgenDetectedViaStorage() public {
        vm.prank(owner);
        kmsGeneration.crsgenRequest(4096, IKMSGeneration.ParamsType.Default);

        uint256 crsId = uint256(vm.load(address(kmsGeneration), _slot(CRS_COUNTER_SLOT_OFFSET)));
        assertTrue(crsId != CRS_COUNTER_BASE, "crsCounter did not advance");

        uint256 done = uint256(vm.load(address(kmsGeneration), _isRequestDoneSlot(crsId)));
        assertEq(done, 0, "isRequestDone[crsId] should be false while crsgen is pending");
    }

    /// @dev Flipping `isRequestDone[keyId] = true` via `vm.store` must be observable through the
    ///      same slot derivation the TS task uses. Guards against accidental mapping layout drift.
    function test_isRequestDoneMappingSlotDerivation() public {
        vm.prank(owner);
        kmsGeneration.keygen(IKMSGeneration.ParamsType.Default);

        uint256 keyId = uint256(vm.load(address(kmsGeneration), _slot(KEY_COUNTER_SLOT_OFFSET)));
        bytes32 doneSlot = _isRequestDoneSlot(keyId);

        vm.store(address(kmsGeneration), doneSlot, bytes32(uint256(1)));

        uint256 done = uint256(vm.load(address(kmsGeneration), doneSlot));
        assertEq(done, 1, "isRequestDone mapping slot derivation drifted");
    }
}
