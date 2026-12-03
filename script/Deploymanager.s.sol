// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {SubscriptionManager} from "../src/SubscriptionManager.sol";
import {MockToken} from "../../test/mock/MockToken.sol";

contract Deploy is Script {
    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(pk);
        address feeRecipient = vm.envOr("FEE_RECIPIENT", deployer);
        uint16 feeBps = uint16(vm.envOr("FEE_BPS", uint256(100)));

        // 46630 = Robinhood testnet, 421614 = Arbitrum Sepolia
        bool isTestnet = block.chainid == 46630 || block.chainid == 421614;

        vm.startBroadcast(pk);
        SubscriptionManager mgr = new SubscriptionManager(deployer, feeRecipient, feeBps);
        console2.log("chainid:", block.chainid);
        console2.log("SubscriptionManager:", address(mgr));
        if (isTestnet) {
            MockToken token = new MockToken();
            console2.log("MockToken (mUSD):", address(token));
        }
        vm.stopBroadcast();
    }
}
