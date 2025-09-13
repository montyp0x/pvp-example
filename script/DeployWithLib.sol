// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Script.sol";
import "forge-std/console2.sol";

import {DiamondUpgrades} from "diamond-foundry/DiamondUpgrades.sol";

contract DeployWithLib is Script {


    function run() external {
        uint256 privateKey = vm.envUint("PRIVATE_KEY");
        address user = vm.addr(privateKey);

        // (опционально) параметры для init
        address ROUTER     = vm.envOr("ROUTER", address(0));
        address NPM   = vm.envOr("NPM_ADDRESS", address(0));
        address POOL         = vm.envOr("POOL_acUSDT_acALPHA", address(0));
        address QUOTER         = vm.envOr("QUOTER", address(0));
        address FACTORY         = vm.envOr("FACTORY", address(0));

        address acUSDT = vm.envOr("acUSDT", address(0));
        address acALPHA = vm.envOr("acALPHA", address(0));
        address acUSDC = vm.envOr("acUSDC", address(0));
        // ─────────────────────────────────────────────────────────────────────────

        vm.startBroadcast(privateKey);

        address diamond = DiamondUpgrades.deployDiamond(
            "bot",
            DiamondUpgrades.DeployOpts({
                owner: user,
                opts: DiamondUpgrades.Options({unsafeLayout: false, allowDualWrite: false, force: false})
            }),
            DiamondUpgrades.InitSpec({target: address(0), data: ""})
        );
        



        vm.stopBroadcast();
    }
}
