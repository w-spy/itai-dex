# ItaiDex — ABA

Custom script + UI for the **ABA** game on Roblox — Violet theme with the ItaiDex brand (logo + wordmark) across the sidebar, header and floating button.

## How to use (one line)

Copy the line below into your executor's script box and press Execute:

```lua
loadstring(game:HttpGet("https://raw.githubusercontent.com/w-spy/itai-dex/main/loader.lua"))()
```

- Works only in **ABA** (placeId `1458767429`)
- Needs an executor that supports `game:HttpGet`, `loadstring` and HTTP (`request` / `http_request` / `syn.request` or `game:HttpGet`)
- Needs an internet connection — the loader verifies your key with the server, then downloads the script and UI for you
- Toggle the UI: **RightShift**
- The loader line above stays the same across versions — you never need to change the link

## Key

A key is required before use — enter it in the **ItaiDex** window that opens when you run the loader. Everything in that window is in English.

- **The window scrolls:** use the mouse wheel, the scrollbar on the right, or click-and-drag the content. The card is deliberately shorter than its content, so the "How it works" tips and footer under the buttons are always a scroll away
- **The window moves:** click-and-hold the top header bar of the card (the strip with the logo and the small "Drag to move" hint, not the × button) and drag it anywhere on screen — the window stays inside the screen edges
- **Reusable across maps:** the footer under the card says only ItaiDex (no map name), so the same key system can be used by scripts for other maps
- Press the **×** button (top-right of the card) to hide the window and play normally; a small **Key Access** pill stays on screen — press it to bring the window back
- Errors (expired/revoked/banned key, ad timeout) reopen the window automatically if you had closed it

- Key format: `IDX-XXXX-XXXX-XXXX` (upper or lower case is fine)
- **Free key:** press “Get Free Key (Watch Ad)” → complete 1 ad task → come back to the game → the loader receives the key for you
  - Free key lasts **24 hours** per ad
  - The same PC can get the next free key after **1 hour**
  - If the browser does not open, press “Copy Key Link” and open it in your browser manually
  - The ad must be completed for the system to issue a key (skipping or closing early gives no key)
  - A claim round lasts 10 minutes — if it times out, press Get Free Key again
- **1 key = 1 device** — the key binds to the first device that uses it
- The key is saved on your device — next time you do not need to type it again (while it is still valid)
- If a key expires, is revoked or is banned → the UI closes and you are back at the key window

## Troubleshooting

| Message | Fix |
| --- | --- |
| `Worker URL is not configured in loader.lua` | This loader build has no server set — tell the owner / wait for an update |
| `Free key cooldown — try again in …` | Wait until 1 hour has passed since your last free key, then press Get Free Key again |
| `Too many requests — wait a moment and try again` | Wait a moment and retry |
| Ad finished but no key (timeout) | Back at the key window, press Get Free Key again (the old round expired) |
| `This key is bound to another device (1 key = 1 device)` | The key belongs to another PC — use your own key, or ask the owner to reset the device |
| `Cannot reach the server — check your internet and try again` | Check your internet and run the loader again |
| `Invalid key — check it and try again` | Check the key for typos and press Verify Key |
| `Key expired — get a new free key` | Press Get Free Key (Watch Ad) to get a new key |
| `This key has been banned` / `This key has been revoked` | The key was disabled by the owner — get a new key |

## Files in this repo

| File | Purpose |
| --- | --- |
| `loader.lua` | The loader (the one-line script users run) — verifies the key, heartbeat, downloads the script and UI from the server |
| `README.md` | This document |

The main script and UI are not in this repo — the server only serves them to requests carrying a valid key/ticket.

## Notes

- The brand name is **ItaiDex** — from "Itai" + "Dex"
- The loader contains no secrets
