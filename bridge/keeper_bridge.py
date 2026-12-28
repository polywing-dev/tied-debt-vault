import os, json, time
from dotenv import load_dotenv
from web3 import Web3
from eth_account import Account
from eth_account.messages import encode_typed_data
from web3.middleware import ExtraDataToPOAMiddleware
from py_clob_client.client import ClobClient
from py_clob_client.clob_types import OrderArgs, OrderType
from py_clob_client.order_builder.constants import BUY

load_dotenv(os.path.expanduser("~/polymarket-bot/.env"))

DRY_RUN = True
SIMULATE_MODE = True
POLYGON_RPC = "https://" + "polygon-bor-rpc." + "publicnode.com"
VAULT_ADDRESS = "0x0000000000000000000000000000000000000000"
ABI_PATH = os.path.abspath(os.path.join(os.path.dirname(__file__), "../out/PolyWingVault.sol/PolyWingVault.json"))

CONDITION_ID = "0x" + "11" * 32
YES_TOKEN_ID = "72095897215599895681149701722606364539867186803340437295210002622844727571825"
NO_TOKEN_ID = "PASTE_NO_TOKEN_ID_HERE"

ANCHOR_SHARES = 10.0
MAX_NO_LIMIT_PRICE = 0.48
PRICE_PUSH_THRESHOLD = 0.005
HEARTBEAT_SECONDS = 240
POLL_INTERVAL_SEC = 5

PRIVATE_KEY = os.getenv("PRIVATE_KEY")
FUNDER_ADDRESS = os.getenv("FUNDER_ADDRESS")


class PolyWingBridge:
    def __init__(self):
        self.w3 = Web3(Web3.HTTPProvider(POLYGON_RPC))
        self.w3.middleware_onion.inject(ExtraDataToPOAMiddleware, layer=0)
        with open(ABI_PATH) as f:
            self.abi = json.load(f)["abi"]

        self.vault = None
        if not DRY_RUN and VAULT_ADDRESS != "0x" + "0" * 40:
            self.vault = self.w3.eth.contract(
                address=Web3.to_checksum_address(VAULT_ADDRESS), abi=self.abi
            )
            self.account = self.w3.eth.account.from_key(PRIVATE_KEY)

        host = "https://" + "clob." + "polymarket.com"
        self.clob = ClobClient(host) if DRY_RUN else ClobClient(
            host, key=PRIVATE_KEY, chain_id=137, signature_type=2, funder=FUNDER_ADDRESS
        )
        if not DRY_RUN:
            self.clob.set_api_creds(self.clob.create_or_derive_api_creds())

        self.sim_anchor_shares = ANCHOR_SHARES
        self.sim_usdc_debt = 0.0
        self.sim_mark_price = 1.00
        self.last_pushed_price = None
        self.last_push_time = 0.0

        self.active_order_id = None
        self.active_order_shares = 0.0
        self.active_order_price = 0.0
        self.active_order_usdc = 0.0
        self.accounted_matched_shares = 0.0

    def should_push_mark(self, yes_bid):
        if self.last_pushed_price is None:
            return True
        moved = abs(yes_bid - self.last_pushed_price) >= PRICE_PUSH_THRESHOLD
        due = (time.time() - self.last_push_time) >= HEARTBEAT_SECONDS
        return moved or due

    def push_mark_price(self, yes_bid):
        scaled = int(round(yes_bid * 1_000_000))
        self.sim_mark_price = yes_bid
        self.last_pushed_price = yes_bid
        self.last_push_time = time.time()

        if DRY_RUN:
            print(f"[ORACLE -> VAULT] Mark = ${yes_bid:.3f}")
            return

        tx = self.vault.functions.updateMarkPrice(
            bytes.fromhex(CONDITION_ID[2:]), scaled
        ).build_transaction({
            "from": self.account.address,
            "nonce": self.w3.eth.get_transaction_count(self.account.address),
            "gas": 120000,
            "gasPrice": self.w3.eth.gas_price,
        })
        signed = self.w3.eth.account.sign_transaction(tx, PRIVATE_KEY)
        tx_hash = self.w3.eth.send_raw_transaction(signed.raw_transaction)
        print(f"[LIVE ORACLE TX] {tx_hash.hex()}")

    def get_available_credit(self):
        if DRY_RUN:
            notional = round(self.sim_anchor_shares * self.sim_mark_price, 6)
            return max(0.0, round(notional - self.sim_usdc_debt, 6))

        raw = self.vault.functions.availableCredit(
            Web3.to_checksum_address(FUNDER_ADDRESS), bytes.fromhex(CONDITION_ID[2:])
        ).call()
        return raw / 1_000_000.0

    def cancel_active_order(self, reason=""):
        if not self.active_order_id:
            return
        if DRY_RUN:
            print(f"[CLOB CANCEL] {self.active_order_id} ({reason})")
        else:
            self.clob.cancel(self.active_order_id)

        self.active_order_id = None
        self.active_order_shares = 0.0
        self.active_order_price = 0.0
        self.active_order_usdc = 0.0
        self.accounted_matched_shares = 0.0

    def place_no_limit_order(self, max_usdc, limit_price):
        if max_usdc < 0.10:
            return
        shares = round(max_usdc / limit_price, 2)
        order_usdc = round(shares * limit_price, 4)
        if shares <= 0:
            return

        if DRY_RUN:
            oid = f"DRY_NO_{int(time.time() * 1000)}"
            print(f"[CLOB LIMIT BUY] {shares} NO @ ${limit_price:.3f} (${order_usdc:.2f})")
        else:
            order = self.clob.create_order(
                OrderArgs(price=limit_price, size=shares, side=BUY, token_id=NO_TOKEN_ID)
            )
            resp = self.clob.post_order(order, OrderType.GTC)
            oid = resp.get("orderID") if isinstance(resp, dict) else None

        self.active_order_id = oid
        self.active_order_shares = shares
        self.active_order_price = limit_price
        self.active_order_usdc = order_usdc
        self.accounted_matched_shares = 0.0

    def settle_partial_fill(self, filled_shares, usdc_spent, exchange_calldata=b""):
        if DRY_RUN:
            self.sim_usdc_debt = round(self.sim_usdc_debt + usdc_spent, 6)
            print(f"[SETTLE -> VAULT] +{filled_shares} NO | +${usdc_spent:.2f} debt | Left: ${self.get_available_credit():.2f}")
            return

        tx = self.vault.functions.atomicSettleExchangeFill(
            Web3.to_checksum_address(FUNDER_ADDRESS),
            bytes.fromhex(CONDITION_ID[2:]),
            int(NO_TOKEN_ID),
            int(round(filled_shares * 1_000_000)),
            int(round(usdc_spent * 1_000_000)),
            exchange_calldata,
        ).build_transaction({
            "from": self.account.address,
            "nonce": self.w3.eth.get_transaction_count(self.account.address),
            "gas": 250000,
            "gasPrice": self.w3.eth.gas_price,
        })
        signed = self.w3.eth.account.sign_transaction(tx, PRIVATE_KEY)
        self.w3.eth.send_raw_transaction(signed.raw_transaction)

    def sync_live_fills(self):
        if DRY_RUN or not self.active_order_id:
            return
        info = self.clob.get_order(self.active_order_id)
        if not isinstance(info, dict):
            return

        matched = float(info.get("size_matched", 0.0))
        delta = round(matched - self.accounted_matched_shares, 6)
        if delta > 0:
            spent = round(delta * self.active_order_price, 6)
            self.accounted_matched_shares = matched
            self.active_order_usdc = max(0.0, round(self.active_order_usdc - spent, 6))
            self.settle_partial_fill(delta, spent)

        if matched >= self.active_order_shares and self.active_order_shares > 0:
            self.active_order_id = None
            self.active_order_usdc = 0.0

    def process_tick(self, yes_bid, no_ask, sim_fill=0.0):
        if DRY_RUN and sim_fill > 0 and self.active_order_id:
            spent = round(sim_fill * self.active_order_price, 6)
            self.active_order_shares = round(self.active_order_shares - sim_fill, 6)
            self.active_order_usdc = max(0.0, round(self.active_order_usdc - spent, 6))
            self.settle_partial_fill(sim_fill, spent)
            if self.active_order_shares <= 0:
                self.active_order_id = None
        else:
            self.sync_live_fills()

        if self.should_push_mark(yes_bid):
            self.push_mark_price(yes_bid)

        credit = self.get_available_credit()
        limit_px = round(min(MAX_NO_LIMIT_PRICE, no_ask), 3)

        if self.active_order_id and self.active_order_usdc > (credit + 0.01):
            self.cancel_active_order(f"credit shrank to ${credit:.2f}")
            self.place_no_limit_order(credit, limit_px)
        elif not self.active_order_id and credit >= 0.10:
            self.place_no_limit_order(credit, limit_px)
        else:
            print(f"[POLL] YES=${yes_bid:.3f} | Credit=${credit:.2f} | Open=${self.active_order_usdc:.2f}")



    def encode_ctf_exchange_fill(self, maker_order_dict, fill_amount_raw):
        order_tuple = (
            int(maker_order_dict["salt"]),
            Web3.to_checksum_address(maker_order_dict["maker"]),
            Web3.to_checksum_address(maker_order_dict["signer"]),
            Web3.to_checksum_address(maker_order_dict["taker"]),
            int(maker_order_dict["tokenId"]),
            int(maker_order_dict["makerAmount"]),
            int(maker_order_dict["takerAmount"]),
            int(maker_order_dict["expiration"]),
            int(maker_order_dict["nonce"]),
            int(maker_order_dict["feeRateBps"]),
            int(maker_order_dict["side"]),
            int(maker_order_dict["signatureType"]),
            bytes.fromhex(maker_order_dict["signature"].removeprefix("0x")),
        )
        selector = self.w3.keccak(
            text="fillOrder((uint256,address,address,address,uint256,uint256,uint256,uint256,uint256,uint256,uint8,uint8,bytes),uint256)"
        )[:4]
        encoded_args = self.w3.codec.encode(
            list(("(uint256,address,address,address,uint256,uint256,uint256,uint256,uint256,uint256,uint8,uint8,bytes)", "uint256")),
            list((order_tuple, int(fill_amount_raw))),
        )
        return selector + encoded_args

    def sign_gasless_deposit(self, user_private_key, condition_id_hex, yes_token_id, amount_shares, ttl_seconds=3600):
        signer = Account.from_key(user_private_key)
        deadline = int(time.time()) + ttl_seconds
        scaled_amount = int(round(amount_shares * 1_000_000))
        vault_addr = Web3.to_checksum_address(VAULT_ADDRESS)
        nonce = 0 if (DRY_RUN or self.vault is None) else self.vault.functions.nonces(signer.address).call()

        typed_data = {
            "types": {
                "EIP712Domain": list((
                    {"name": "name", "type": "string"},
                    {"name": "version", "type": "string"},
                    {"name": "chainId", "type": "uint256"},
                    {"name": "verifyingContract", "type": "address"},
                )),
                "DepositAndActivate": list((
                    {"name": "user", "type": "address"},
                    {"name": "conditionId", "type": "bytes32"},
                    {"name": "yesTokenId", "type": "uint256"},
                    {"name": "amount", "type": "uint128"},
                    {"name": "nonce", "type": "uint256"},
                    {"name": "deadline", "type": "uint256"},
                )),
            },
            "primaryType": "DepositAndActivate",
            "domain": {
                "name": "PolyWingVault",
                "version": "1",
                "chainId": 137,
                "verifyingContract": vault_addr,
            },
            "message": {
                "user": signer.address,
                "conditionId": bytes.fromhex(condition_id_hex[2:]),
                "yesTokenId": int(yes_token_id),
                "amount": scaled_amount,
                "nonce": nonce,
                "deadline": deadline,
            },
        }

        signable = encode_typed_data(full_message=typed_data)
        signed = Account.sign_message(signable, private_key=user_private_key)
        return signer.address, deadline, signed.v, signed.r.to_bytes(32, "big"), signed.s.to_bytes(32, "big")

    def relay_gasless_deposit(self, user_addr, condition_id_hex, yes_token_id, amount_shares, deadline, v, r_bytes, s_bytes):
        scaled_amount = int(round(amount_shares * 1_000_000))
        if DRY_RUN:
            print(f"[RELAYER DRY RUN] Verified EIP-712 sig for {user_addr} | Amount: {amount_shares} shares | v={v}")
            return
        tx = self.vault.functions.depositAndActivateWithSig(
            Web3.to_checksum_address(user_addr),
            bytes.fromhex(condition_id_hex[2:]),
            int(yes_token_id),
            scaled_amount,
            deadline,
            v,
            r_bytes,
            s_bytes,
        ).build_transaction({
            "from": self.account.address,
            "nonce": self.w3.eth.get_transaction_count(self.account.address),
            "gas": 160000,
            "gasPrice": self.w3.eth.gas_price,
        })
        signed_tx = self.w3.eth.account.sign_transaction(tx, PRIVATE_KEY)
        tx_hash = self.w3.eth.send_raw_transaction(signed_tx.raw_transaction)
        print(f"[LIVE RELAY TX] depositAndActivateWithSig: {tx_hash.hex()}")

def run_sim():
    bridge = PolyWingBridge()
    ticks = [
        (0.944, 0.472, 0.0),
        (0.944, 0.472, 0.0),
        (0.944, 0.472, 10.0),
        (0.850, 0.378, 0.0),
        (0.850, 0.378, 10.0),
    ]
    for i, (yb, na, fill) in enumerate(ticks, 1):
        print(f"--- Tick {i} ---")
        bridge.process_tick(yb, na, sim_fill=fill)
    print(f"\nDone | Total Debt: ${bridge.sim_usdc_debt:.2f} | Remaining Credit: ${bridge.get_available_credit():.2f}")


def run_live():
    bridge = PolyWingBridge()
    while True:
        try:
            yb = float(bridge.clob.get_order_book(YES_TOKEN_ID).bids.pop(0).price)
            na = float(bridge.clob.get_order_book(NO_TOKEN_ID).asks.pop(0).price)
            bridge.process_tick(yb, na)
        except Exception as e:
            print(f"[ERROR] {e}")
        time.sleep(POLL_INTERVAL_SEC)


if __name__ == "__main__":
    run_sim() if SIMULATE_MODE else run_live()
