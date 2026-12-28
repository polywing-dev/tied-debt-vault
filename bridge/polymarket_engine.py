import os
import time
from dotenv import load_dotenv
from py_clob_client.client import ClobClient
from py_clob_client.clob_types import OrderArgs, OrderType
from py_clob_client.order_builder.constants import BUY, SELL

load_dotenv(os.path.expanduser("~/polymarket-bot/.env"))

class PolyEngine:
    def __init__(self, dry_run=True):
        self.dry_run = dry_run
        self.host = "https://" + "clob." + "polymarket.com"
        self.key = os.getenv("PRIVATE_KEY")
        self.funder = os.getenv("FUNDER_ADDRESS")
        self.client = None

        if not self.dry_run:
            self.client = ClobClient(
                self.host,
                key=self.key,
                chain_id=137,
                signature_type=2,
                funder=self.funder,
            )
            self.client.set_api_creds(self.client.create_or_derive_api_creds())

    def _get_public_client(self):
        if self.client is None:
            self.client = ClobClient(self.host)
        return self.client

    def live_feed(self, token_id, poll_sec=5):
        client = self._get_public_client()
        last_hash = None
        last_time = time.time()

        while True:
            try:
                now = time.time()
                elapsed = now - last_time
                last_time = now

                book = client.get_order_book(token_id)
                if not book.bids or not book.asks:
                    time.sleep(poll_sec)
                    continue

                best_bid = float(book.bids[0].price)
                best_ask = float(book.asks[0].price)
                book_hash = f"{best_bid}-{best_ask}-{len(book.bids)}-{len(book.asks)}"

                # Pause active market timer if the book stops updating
                if book_hash == last_hash and elapsed > 60:
                    time.sleep(poll_sec)
                    continue
                last_hash = book_hash

                yield (best_ask, best_bid, elapsed)
            except Exception as e:
                print(f"[ENGINE] Connection/API hiccup (timer paused): {e}")

            time.sleep(poll_sec)

    def place_limit_buy(self, token_id, price, shares):
        if self.dry_run:
            fake_id = f"DRY_BUY_{int(time.time() * 1000)}"
            print(f"[DRY RUN] Simulated LIMIT BUY: {shares} shares @ ${price:.3f} (id={fake_id})")
            return fake_id
        order = self.client.create_order(
            OrderArgs(price=price, size=shares, side=BUY, token_id=token_id)
        )
        resp = self.client.post_order(order, OrderType.GTC)
        print("[LIVE] Order response:", resp)
        return resp.get("orderID") if isinstance(resp, dict) else None

    def place_limit_sell(self, token_id, price, shares):
        if self.dry_run:
            fake_id = f"DRY_SELL_{int(time.time() * 1000)}"
            print(f"[DRY RUN] Simulated LIMIT SELL: {shares} shares @ ${price:.3f} (id={fake_id})")
            return fake_id
        order = self.client.create_order(
            OrderArgs(price=price, size=shares, side=SELL, token_id=token_id)
        )
        resp = self.client.post_order(order, OrderType.GTC)
        print("[LIVE] Order response:", resp)
        return resp.get("orderID") if isinstance(resp, dict) else None

    def cancel_order(self, order_id):
        if not order_id:
            return
        if self.dry_run:
            print(f"[DRY RUN] Simulated CANCEL order {order_id}")
            return
        resp = self.client.cancel(order_id)
        print("[LIVE] Cancel response:", resp)
