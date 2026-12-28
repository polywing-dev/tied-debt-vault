import json
from web3 import Web3
from web3.middleware import ExtraDataToPOAMiddleware

w3 = Web3(Web3.HTTPProvider("http://127.0.0.1:8545"))
w3.middleware_onion.inject(ExtraDataToPOAMiddleware, layer=0)
assert w3.is_connected(), "Anvil not running! Start anvil on port 8545 in another tab first."

keeper = w3.eth.accounts.pop(0)
lp     = w3.eth.accounts.pop(0)
trader = w3.eth.accounts.pop(0)

REAL_CTF      = Web3.to_checksum_address("0x4D97DCd97eC945f40cF65F87097ACe5EA0476045")
REAL_USDC     = Web3.to_checksum_address("0x2791Bca1f2de4661ED88A30C99A7a9449Aa84174")
POLY_EXCHANGE = Web3.to_checksum_address("0x4bFb41d5B3570DeFd03C39a9A4D8dE6Bd8B8982E")

OUT_DIR = "../out/PolyWingVault.sol"
with open(f"{OUT_DIR}/PolyWingVault.json") as f:
    vault_art = json.load(f)
with open(f"{OUT_DIR}/IERC20.json") as f:
    erc20_abi = json.load(f)["abi"]

def send_tx(fn_call, sender, gas=3_000_000):
    h = fn_call.transact({"from": sender, "gas": gas})
    return w3.eth.wait_for_transaction_receipt(h)

# 1. Deploy PolyWingVault onto local Polygon fork
VaultFactory = w3.eth.contract(abi=vault_art["abi"], bytecode=vault_art["bytecode"]["object"])
receipt = send_tx(VaultFactory.constructor(REAL_CTF, REAL_USDC, POLY_EXCHANGE, keeper), keeper, gas=5_000_000)
vault_addr = receipt.contractAddress
vault = w3.eth.contract(address=vault_addr, abi=vault_art["abi"])
print(f"[1/6] Deployed PolyWingVault on Polygon Fork: {vault_addr} (Gas: {receipt.gasUsed})")

usdc = w3.eth.contract(address=REAL_USDC, abi=erc20_abi)

def ctf_tx(sender, sig, types, args):
    selector = w3.keccak(text=sig)[:4]
    encoded = w3.codec.encode(types, args)
    h = w3.eth.send_transaction({"from": sender, "to": REAL_CTF, "data": selector + encoded, "gas": 1_000_000})
    return w3.eth.wait_for_transaction_receipt(h)

def ctf_call(sig, types, args, out_types):
    selector = w3.keccak(text=sig)[:4]
    encoded = w3.codec.encode(types, args)
    raw = w3.eth.call({"to": REAL_CTF, "data": selector + encoded})
    return w3.codec.decode(out_types, raw)[0]

# 2. Impersonate Polymarket CTFExchange (holds millions of real USDC.e) to fund LP & Trader
w3.provider.make_request("anvil_impersonateAccount", list((POLY_EXCHANGE,)))
w3.provider.make_request("anvil_setBalance", list((POLY_EXCHANGE, hex(10 * 10**18))))

send_tx(usdc.functions.transfer(lp, 1_000_000_000), POLY_EXCHANGE)
send_tx(usdc.functions.transfer(trader, 50_000_000), POLY_EXCHANGE)
w3.provider.make_request("anvil_stopImpersonatingAccount", list((POLY_EXCHANGE,)))

send_tx(usdc.functions.approve(vault_addr, 2**256 - 1), lp)
send_tx(vault.functions.deposit(1_000_000_000, lp), lp)
print("[2/6] LP funded PolyWingVault with 1,000.00 real USDC.e")

# 3. Prepare condition & split $10.00 USDC.e into 10 YES + 10 NO shares on live Polymarket CTF
q_id = w3.keccak(text="ANVIL_POLYWING_ASSERTED_V1")
ctf_tx(keeper, "prepareCondition(address,bytes32,uint256)", list(("address", "bytes32", "uint256")), list((keeper, q_id, 2)))
cond_id = w3.solidity_keccak(list(("address", "bytes32", "uint256")), list((keeper, q_id, 2)))

yes_col = ctf_call("getCollectionId(bytes32,bytes32,uint256)", list(("bytes32", "bytes32", "uint256")), list((b"\x00"*32, cond_id, 1)), list(("bytes32",)))
no_col  = ctf_call("getCollectionId(bytes32,bytes32,uint256)", list(("bytes32", "bytes32", "uint256")), list((b"\x00"*32, cond_id, 2)), list(("bytes32",)))
yes_id  = ctf_call("getPositionId(address,bytes32)", list(("address", "bytes32")), list((REAL_USDC, yes_col)), list(("uint256",)))
no_id   = ctf_call("getPositionId(address,bytes32)", list(("address", "bytes32")), list((REAL_USDC, no_col)), list(("uint256",)))

send_tx(usdc.functions.approve(REAL_CTF, 2**256 - 1), trader)
send_tx(usdc.functions.approve(vault_addr, 2**256 - 1), trader)
ctf_tx(trader, "splitPosition(address,bytes32,bytes32,uint256[],uint256)", list(("address", "bytes32", "bytes32", "uint256[]", "uint256")), list((REAL_USDC, b"\x00"*32, cond_id, list((1, 2)), 10_000_000)))
ctf_tx(trader, "setApprovalForAll(address,bool)", list(("address", "bool")), list((vault_addr, True)))
print("[3/6] Trader split $10.00 USDC.e into 10 YES + 10 NO shares on Polymarket CTF")

# 4. Single-tx depositAndActivate (locks 10 YES + pays flat $0.005 fee)
rec_act = send_tx(vault.functions.depositAndActivate(cond_id, yes_id, 10_000_000), trader)
print(f"[4/6] 1-Tx depositAndActivate executed! Gas used: {rec_act.gasUsed} | Flat fee collected: ${vault.functions.accruedTreasuryFees().call() / 1e6:.3f}")

# 5. Keeper pushes mark $0.944 -> first 5 NO fill ($4.72); then drops to $0.850 -> second 5 NO fill ($3.78)
send_tx(vault.functions.updateMarkPrice(cond_id, 944_000), keeper)
send_tx(vault.functions.settleLimitFill(cond_id, no_id, 5_000_000, 4_720_000), trader)

send_tx(vault.functions.updateMarkPrice(cond_id, 850_000), keeper)
send_tx(vault.functions.settleLimitFill(cond_id, no_id, 5_000_000, 3_780_000), trader)
print(f"[5/6] Settled 2 dynamic partial fills ($4.72 + $3.78 = $8.50 / 85% notional) | Remaining credit: ${vault.functions.availableCredit(trader, cond_id).call() / 1e6:.2f}")

# 6. Merge 10 paired YES+NO wings on Polymarket CTF -> unlocks $10.00 USDC.e, repays $8.50 debt, returns $1.50 surplus
rec_merge = send_tx(vault.functions.mergePairedWings(cond_id), trader)
send_tx(vault.functions.closeAndWithdraw(cond_id, yes_id, no_id), trader)

final_usdc = usdc.functions.balanceOf(trader).call() / 1e6
assert vault.functions.accruedTreasuryFees().call() == 5_000, "Flat fee mismatch"
assert abs(final_usdc - 49.995) < 1e-6, f"Balance mismatch: {final_usdc}"
assert vault.functions.accruedTreasuryFees().call() == 5_000, "Flat fee mismatch"
assert abs(final_usdc - 49.995) < 1e-6, f"Balance mismatch: {final_usdc}"
assert vault.functions.accruedTreasuryFees().call() == 5_000, "Flat fee mismatch"
assert abs(final_usdc - 49.995) < 1e-6, f"Balance mismatch: {final_usdc}"
print(f"[6/6] Merged & closed! (Merge gas: {rec_merge.gasUsed}) | Trader final USDC.e: ${final_usdc:.3f} (Started $50.000 - $0.005 flat fee = $49.995)")
