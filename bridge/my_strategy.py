from polymarket_engine import PolyEngine

# ==========================================
# 1. CONFIG (Change these for any market)
# ==========================================
DRY_RUN = True                  # Keep True for testing; False for live orders
SIMULATE_FIRST = True           # True = run 1-second fake price test; False = watch live market
TOKEN_ID = "72095897215599895681149701722606364539867186803340437295210002622844727571825"
MAX_BUDGET_USDC = 10.0          # Total USDC allocated to this bet (shares = budget / limit_price)

# Absolute probability point shifts (e.g., 0.02 = +2 cents / +2%)
STEP1_TRIGGER_PTS = 0.02        # +2% rise starts the 30-min watch
INSTANT_BUY_PTS   = 0.08        # +8% rise buys immediately
LIMIT_30M_PTS     = 0.05        # At 30 active mins -> limit buy at baseline + 5%
LIMIT_60M_PTS     = 0.04        # At 60 active mins -> limit buy at baseline + 4%
LIMIT_200M_PTS    = 0.038       # At 200 active mins -> limit buy at baseline + 3.8%


# ==========================================
# 2. YOUR STATE MACHINE BRAIN
# ==========================================
def run_strategy(engine, price_feed):
    state = {
        "phase": "IDLE",            # IDLE -> WATCHING -> ORDER_30M -> ORDER_60M -> DONE
        "baseline": None,           # Starting price before the +2% jump
        "active_secs": 0.0,         # Active market seconds since +2% triggered
        "active_order_id": None,    # Tracks open limit order so it can be replaced cleanly
    }

    for ask, bid, elapsed in price_feed:
        # Lock initial baseline on the very first live tick
        if state["baseline"] is None:
            state["baseline"] = ask
            print(f"[INIT] Baseline locked at ${ask:.3f}")
            continue

        diff = round(ask - state["baseline"], 4)

        # --- PHASE 1: IDLE (Waiting for +2% rise) ---
        if state["phase"] == "IDLE":
            if diff >= STEP1_TRIGGER_PTS:
                state["phase"] = "WATCHING"
                state["active_secs"] = 0.0
                print(f"[STEP 1 TRIGGERED] Ask ${ask:.3f} (+{diff*100:.1f}% above baseline). Starting active clock.")
            else:
                # Slowly drift baseline down if market drops before triggering
                if ask < state["baseline"]:
                    state["baseline"] = ask
                print(f"[IDLE] Ask ${ask:.3f} (Base ${state['baseline']:.3f}, diff {diff*100:+.1f}%)")

        # --- PHASE 2: WATCHING & TIMED LADDER ---
        elif state["phase"] in ("WATCHING", "ORDER_30M", "ORDER_60M"):
            # Abort & reset if price falls back below +2% before an order fills
            if diff < STEP1_TRIGGER_PTS:
                print(f"[RESET] Ask ${ask:.3f} fell below +2%. Canceling any open order & resetting to IDLE.")
                if state["active_order_id"]:
                    engine.cancel_order(state["active_order_id"])
                    state["active_order_id"] = None
                state["phase"] = "IDLE"
                state["baseline"] = ask
                state["active_secs"] = 0.0
                continue

            state["active_secs"] += elapsed
            mins = state["active_secs"] / 60.0

            # Instant +8% breakout rule (before 30m limit order is placed)
            if state["phase"] == "WATCHING" and diff >= INSTANT_BUY_PTS:
                target_px = round(min(0.99, ask), 2)
                shares = round(MAX_BUDGET_USDC / target_px, 2)
                print(f"\n>>> [+8% BREAKOUT] Ask ${ask:.3f} (+{diff*100:.1f}%). Buying {shares} shares @ ${target_px:.2f}!")
                engine.place_limit_buy(TOKEN_ID, target_px, shares)
                state["phase"] = "DONE"
                break

            # Minute 30 -> Set Limit Order at Baseline + 5%
            if state["phase"] == "WATCHING" and mins >= 30.0:
                target_px = round(min(0.99, state["baseline"] + LIMIT_30M_PTS), 2)
                shares = round(MAX_BUDGET_USDC / target_px, 2)
                print(f"\n>>> [30 MIN REACHED] Still +{diff*100:.1f}%. Setting +5% Limit Buy: {shares} shares @ ${target_px:.2f}")
                state["active_order_id"] = engine.place_limit_buy(TOKEN_ID, target_px, shares)
                state["phase"] = "ORDER_30M"

            # Minute 60 -> Replace with Limit Order at Baseline + 4%
            elif state["phase"] == "ORDER_30M" and mins >= 60.0:
                engine.cancel_order(state["active_order_id"])
                target_px = round(min(0.99, state["baseline"] + LIMIT_60M_PTS), 2)
                shares = round(MAX_BUDGET_USDC / target_px, 2)
                print(f"\n>>> [60 MIN REACHED] Replacing with +4% Limit Buy: {shares} shares @ ${target_px:.2f}")
                state["active_order_id"] = engine.place_limit_buy(TOKEN_ID, target_px, shares)
                state["phase"] = "ORDER_60M"

            # Minute 200 -> Replace with Limit Order at Baseline + 3.8%
            elif state["phase"] == "ORDER_60M" and mins >= 200.0:
                engine.cancel_order(state["active_order_id"])
                target_px = round(min(0.99, state["baseline"] + LIMIT_200M_PTS), 3)
                shares = round(MAX_BUDGET_USDC / target_px, 2)
                print(f"\n>>> [200 MIN REACHED] Replacing with +3.8% Limit Buy: {shares} shares @ ${target_px:.3f}")
                state["active_order_id"] = engine.place_limit_buy(TOKEN_ID, target_px, shares)
                state["phase"] = "DONE"
                break
            else:
                print(f"[{state['phase']}] Ask ${ask:.3f} (+{diff*100:.1f}%) | Active Time: {mins:.1f} min")


# ==========================================
# 3. FAST-FORWARD SIMULATOR & LAUNCHER
# ==========================================
def fake_price_stream():
    # Simulates: Start at $0.50 -> jumps to $0.52 (+2%) -> holds through 30m, 60m, and 200m
    ticks = [
        (0.50, 0.49, 5),     # Baseline locks at $0.50
        (0.52, 0.51, 5),     # +2% triggers Step 1!
        (0.53, 0.52, 1800),  # +30 active mins -> places +5% ($0.55) limit order
        (0.525, 0.515, 1800),# +60 active mins -> replaces with +4% ($0.54) limit order
        (0.522, 0.512, 8400),# +200 active mins -> replaces with +3.8% ($0.538) limit order
    ]
    for t in ticks:
        yield t

if __name__ == "__main__":
    engine = PolyEngine(dry_run=DRY_RUN)
    if SIMULATE_FIRST:
        print("=== RUNNING 1-SECOND FAST-FORWARD SIMULATION ===")
        run_strategy(engine, fake_price_stream())
    else:
        print("=== RUNNING LIVE ORDER-BOOK WATCHER ===")
        run_strategy(engine, engine.live_feed(TOKEN_ID, poll_sec=5))
