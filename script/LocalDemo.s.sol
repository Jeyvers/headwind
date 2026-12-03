// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script} from "forge-std/Script.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";

import {Deployers} from "test/utils/Deployers.sol";

import {Headwind} from "../src/Headwind.sol";

/// @notice Sets up a complete Headwind playground on a local anvil node for the frontend in `frontend/`.
/// Deploys Uniswap v4, two test tokens and the hook, creates the pool, funds the demo accounts and writes
/// every address to `frontend/deployment.json`.
///     anvil
///     forge script script/LocalDemo.s.sol --rpc-url http://127.0.0.1:8545 --broadcast
/// Uses anvil's well-known default keys; it refuses to run on any other chain.
contract LocalDemoScript is Script, Deployers {
    // anvil default accounts 0-3
    uint256 constant CURATOR_KEY = 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80;
    uint256 constant ALICE_KEY = 0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d;
    uint256 constant BOB_KEY = 0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a;
    uint256 constant TRADER_KEY = 0x7c852118294e51e653712a81e05800f419141751be58f605c371e15141b007a6;

    int24 constant TICK_LOWER = -600;
    int24 constant TICK_UPPER = 600;
    uint64 constant NOTICE_PERIOD = 6 hours;
    uint64 constant EXECUTION_WINDOW = 1 days;
    uint24 constant FEE = 3000;
    int24 constant TICK_SPACING = 60;
    uint160 constant SQRT_PRICE_1_1 = 79228162514264337593543950336;

    function _etch(address target, bytes memory bytecode) internal override {
        vm.rpc("anvil_setCode", string.concat('["', vm.toString(target), '","', vm.toString(bytecode), '"]'));
    }

    function run() external {
        require(block.chainid == 31337, "LocalDemo: anvil only");
        address curator = vm.addr(CURATOR_KEY);
        address alice = vm.addr(ALICE_KEY);
        address bob = vm.addr(BOB_KEY);
        address trader = vm.addr(TRADER_KEY);

        vm.startBroadcast(CURATOR_KEY);
        deployArtifacts();

        MockERC20 tokenA = new MockERC20("Token A", "TKA", 18);
        MockERC20 tokenB = new MockERC20("Token B", "TKB", 18);
        (MockERC20 token0, MockERC20 token1) = address(tokenA) < address(tokenB) ? (tokenA, tokenB) : (tokenB, tokenA);
        address[3] memory users = [alice, bob, trader];
        for (uint256 i; i < users.length; i++) {
            token0.mint(users[i], 100_000 ether);
            token1.mint(users[i], 100_000 ether);
        }

        uint160 flags =
            uint160(Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG);
        bytes memory args =
            abi.encode(poolManager, curator, TICK_LOWER, TICK_UPPER, NOTICE_PERIOD, EXECUTION_WINDOW);
        (address hookAddress, bytes32 salt) = HookMiner.find(CREATE2_FACTORY, flags, type(Headwind).creationCode, args);
        Headwind hook =
            new Headwind{salt: salt}(poolManager, curator, TICK_LOWER, TICK_UPPER, NOTICE_PERIOD, EXECUTION_WINDOW);
        require(address(hook) == hookAddress, "LocalDemo: hook address mismatch");

        PoolKey memory key = PoolKey(
            Currency.wrap(address(token0)), Currency.wrap(address(token1)), FEE, TICK_SPACING, IHooks(address(hook))
        );
        poolManager.initialize(key, SQRT_PRICE_1_1);
        vm.stopBroadcast();

        // LPs approve the hook; the trader approves the swap router.
        _approve(ALICE_KEY, token0, token1, address(hook));
        _approve(BOB_KEY, token0, token1, address(hook));
        _approve(TRADER_KEY, token0, token1, address(swapRouter));

        string memory o = "deployment";
        vm.serializeAddress(o, "poolManager", address(poolManager));
        vm.serializeAddress(o, "swapRouter", address(swapRouter));
        vm.serializeAddress(o, "token0", address(token0));
        vm.serializeAddress(o, "token1", address(token1));
        vm.serializeUint(o, "fee", FEE);
        vm.serializeInt(o, "tickSpacing", TICK_SPACING);
        string memory json = vm.serializeAddress(o, "hook", address(hook));
        vm.writeJson(json, "./frontend/deployment.json");
    }

    function _approve(uint256 key, MockERC20 token0, MockERC20 token1, address spender) internal {
        vm.startBroadcast(key);
        token0.approve(spender, type(uint256).max);
        token1.approve(spender, type(uint256).max);
        vm.stopBroadcast();
    }
}
