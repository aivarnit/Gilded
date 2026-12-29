# Gilded

A gold-making addon for **World of Warcraft: Forever**, plus a small Windows app that keeps it
fed with live auction house prices.

- **Addon:** vendor flips, crafting profit (AH and vendor resale), shopping lists, a full
  buy/sell ledger, bag value, price tooltips, a minimap button and a tab in the auction house.
- **Gilded app:** sits in the system tray, downloads fresh prices every hour, installs and
  updates the addon, and finds your WoW folder by itself. You don't need an API key.

```
Gilded/       the addon
app/          the Gilded desktop app (Go: tray icon + WebView2 window)
GildedSync/   price fetcher (Python): powers the hourly feed, or run it yourself with your own key
tests/        addon tests (Lua 5.1 against a mocked WoW API), sync tests; app tests live in app/
```

## Install (players)

### Quickest: just the addon

1. Download **[Gilded.zip](../../releases/download/feed/Gilded.zip)**. It's rebuilt with every
   price update, so current prices and up to 14 days of price history are already inside.
2. Copy the `Gilded` folder into `World of Warcraft\_forever_\Interface\AddOns` and restart WoW.
3. Gilded picks your character's auction house (such as PvE Alliance) from its ruleset and faction.
   `/gilded house` shows which one it uses. Trading at Blackwater? Scan there once and Gilded
   switches to it, until you scan your own faction's auction house again.

Prices stay as they were when you downloaded, plus whatever you scan. For prices that keep
updating by themselves, use the app instead:

### With automatic updates: the app

1. Download **Gilded.exe** from the latest [release](../../releases/latest).
2. Run it. It finds WoW: Forever, installs the addon, and starts downloading prices.
   If it can't find WoW, paste the folder (the one that contains `_forever_`) in Settings.
3. Restart WoW once. After that, type `/reload` whenever you want the newest prices.
   The app checks for new ones every 15 minutes, and they change about once an hour.
4. Optional: tick **Start Gilded with Windows**. Closing the window keeps it in the tray.

**"Windows protected your PC"?** The app isn't code-signed (signing certificates cost money),
so Windows SmartScreen warns about any new unsigned app. Click **More info → Run anyway**.
Every release is built by GitHub Actions straight from this source code. The release lists
the SHA-256 of each file so you can check your download.

**Antivirus says it's a virus?** Don't allow it straight away. First check that your file is
the real one: `Get-FileHash Gilded.exe` in PowerShell must match `SHA256SUMS.txt` in the
release. If it doesn't, delete the file. If it does, please open an issue with the name of the
threat, so the false alarm can be reported. The addon zip works on its own without the exe
(see below).

**Playing on a second PC?** Prices and history come with the download. Your ledger, settings and
shopping list are yours alone: copy `WTF\Account\<account>\SavedVariables\Gilded.lua` across
with WoW closed.

**Where history comes from:** the price feed adds one entry per item per day, for every auction
house, and keeps 30 days (`history-us.json.gz` on the feed release). Gear with a suffix
("of the Bear") has a price for each suffix since the end of December 2026; with all auction houses
picked, the app installs the last 7 days of those and 14 of everything else. `GildedSync/history-seed.json.gz`
is the starting point: prices one player recorded in December 2026.

## How to check a price

Hover the row of stats in the item window or use `/gilded price <item link or ID>`.
Compare the selected snapshot with the scan, feed observation and publication ages.
The item window also shows live search results while the auction house is open.
Diagnostics describe the stored data used by the calculators.

- **Lowest** is the cheapest advertised unit. **Market** is the lower median by
  quantity. One 1g listing alongside four 10g listings gives a 1g low and a 10g market.
  Ties use the cheaper side. Thin markets and large postings can still skew this.
- **History** uses the daily mean of distinct snapshot medians. For overlapping days
  the source with more observations wins, then the later observation. Both lows count.
  Model 2 history takes over per item as soon as it exists. Legacy history stays on the
  chart. Expect fewer history-based deals until enough new days accumulate.
- **Buying** uses the cheapest available quantities, then vendor supply when cheaper.
  The feed includes up to 32 price levels or whole lots. Full scans have all listings
  until logout, then up to eight. A legacy price alone quotes one unit. Insufficient
  depth without a vendor leaves profit unknown. Verify live availability before buying.
  Feed buyout stacks are indivisible. Replicate scans estimate by unit because they
  do not reliably distinguish divisible commodity stock from whole lots.
- **Crafts** use the lower of the current ask and established historical reference
  before the cut. **Bags** use the historical reference when available. These are
  valuations, not guaranteed sales. Vendor flips wait for a game-verified price.
- **Est/day** counts likely removals. Matching replacements are discounted, but
  cancellations, expirations and unrelated new postings can bias the result.
  Short feed windows show only the count observed so far. The ledger keeps actual
  personal transactions separate. Confidence describes price consistency only.

Open the addon with `/gilded`, the coin button on the minimap, or the **Gilded** tab at the
bottom of the auction house.

```
2. WHAT IT DOES
---------------
Vendor Flips   Every auction priced BELOW what a vendor pays for it, sorted by
               profit. Click a row, then click Buy in the bar at the bottom. It
               buys only the units under vendor price, never your own listings,
               and cancels if the price changes before you confirm.

BoE            Random-name gear ("of the Bear", "of Healing") listed for less than its
               name is worth. Gilded learns what each name adds from all the gear
               you scan, so it can value a combination that's rarely listed. Shows
               the profit after the AH cut, the 24h deposit (red if you couldn't
               afford to list it). "Price data" says how well the price is known,
               not whether it will sell: High needs 3 or more past days of that exact
               item at about the same price. The resell price is just under the
               cheapest other copy, bargains included. Demand uses inferred
               removals of the exact suffix after two hours of coverage. Values are
               estimates from asking prices. The Suffix button shows only the
               names you tick, such as "of the Tiger". Works from the download; a newer
               scan of your own wins. Click for the chart, Alt+click to buy.
               Before you buy, it looks at what's listed right now and warns you if
               a new cheaper copy means the resale no longer pays after the AH cut.

Crafting       Every recipe you know (open each profession window once so Gilded
               can learn it), ranked by profit. It shows profit selling on the AH
               (after the AH cut) and selling to a vendor. Mats are priced at the
               cheaper of the AH and a vendor. Hover a recipe to see its mats.
               Pick a recipe, set "Crafts", then click "Add mats to shopping list".
               Untick "Known recipes only" to see every recipe in the game (needs
               live prices).
               The game's own profession window also shows "To craft" (what the
               mats cost) and "Profit" (selling on the AH, after the AH cut) under
               the reagents. Hover them for the details.

Shopping       Mats you still need (it counts what's in your bags and bank).
               Left-click an item to buy it on the AH. It pays up to the current
               price plus your tolerance (Settings). At a vendor, click "Buy vendor
               mats here". Right-click removes an item from the list.

Sell           What you can auction from your bags, with a suggested price and the
               reason for it: 1c under the cheapest, its usual price, or what a gear
               name is worth. It ignores a few bargains, never undercuts you, and
               won't suggest less than your break-even price: what you paid plus lost
               deposits and the AH cut. Click an item to check what's listed
               right now, see the deposit for 2h, 8h and 24h and how many are ahead
               of you, then click Post. One click posts one listing; posting at a
               loss takes a second click.

               When you open the auction house with things you bought to resell,
               or that came back unsold, a small window lines them up: it checks
               what's listed, sets the price and waits. Keep clicking List, once
               per listing. Listings run 8 hours unless you change it. It leaves
               out mats from your shopping list, and items a vendor pays more for.
               The last known price shows at once; after 2 seconds you can list without
               waiting for the check ("List now"). If the auction house doesn't answer,
               that price stays, marked as not checked, with "List anyway". /gilded check shows what
               the last price check asked and got back.
               Skip leaves one for later; right-click Skip to never list it.
               "List my flips" opens the window again; Settings turns it off.

Ledger         Raw gold covers looted coins, group shares and quest payouts.
               /gilded gold shows this character's totals since login or reload
               and an hourly rate after one minute. Wallet changes alone are
               ignored so collecting AH mail will not count twice.

               Player trades record the partner, money and items on both sides
               after the game confirms success. Hover for details. Totals show
               gross flows and each row shows net money. Only a single stack
               exchanged for money gets an item price. Gifts, bundles and swaps
               stay in Transactions. Recording starts when the addon is loaded.

               AH and vendor purchases and sales are tracked too. Select a
               source and optionally This character only before exporting CSV.
               Profit by item uses only attributable transactions. Totals cover
               today, 7 days, 30 days and all time, plus profit by item. It has a
               CSV export. Click "Transactions" to switch to "Flips": one row for
               each auction house purchase, with what you paid, deposits lost on
               listings that expired or were cancelled, the price that breaks even
               (it covers all that and the AH cut), what you got and the profit.
               Hover one for details. Right-click
               something you kept or used to take it off the list. If you got
               something back that you sold to a vendor, click its "Sold (vendor)"
               status twice to make it unsold again (vendor buyback does that by
               itself). In
               "Transactions", Shift+right-click removes a wrong entry. AH sales and buys are read from the mail Blizzard sends
               you. Open your mailbox and it books them automatically, even if
               another mail addon loots them.

Bags           What your bags are worth on the AH, to a vendor, and selling each
               item wherever it pays more. The same totals show when you hover the
               backpack button.

Tooltips       Selected AH price, stack value, estimated sales, vendor price
               and material cost for things you can craft.

Search         Shift+click any item in Gilded to put its name in the auction
               house's search box, then press Enter. It opens the Buy tab and
               clears the category picked on the left, so nothing is hidden.

Scanning       When you open the AH, Gilded runs a full scan automatically.
               It waits until you're done listing, and reads a bit per frame so
               the game keeps running; a big auction house takes a minute or so.
               Blizzard allows one every 15 minutes. /gilded scan starts one by
               hand.

Minimap        Left-click opens Gilded, right-click opens settings, drag to move.
               The tooltip shows bag value and today's profit. /gilded minimap
               hides or shows it.

Commands       /gilded  scan | flips | ahflips | names | craft | shop | sell | ledger | gold | bags | house |
               minimap | price <item name or link> | check | diag

Something wrong? /gilded diag prints the client version, the last scan result
and any errors. Paste that when reporting a problem.


4. GOOD TO KNOW
---------------
- Every purchase needs your click. That's a Blizzard rule, and it's safer.
- Random-enchant gear ("of the Bear") is priced per suffix, from the
  download and your own scans. A scan reads gear the game is still loading for up to about
  30 seconds more, so keep the auction house open until it says it's done.
- Vendor prices for mats sold by NPCs (thread, vials, flux, dyes) are learned
  the first time you open a merchant that sells them. Until then those mats are
  priced from the AH.
- Lost AH deposits are booked when the unsold item is in your mailbox. Gilded notes
  the deposit when you list something, in any window, so listings made before this
  version (or on another PC) show "?" instead.
- Neutral / Blackwater auction house? Set the AH cut to 15% in Settings.
- WoW: Forever is brand new and its API is still changing. If something looks
  off, /gilded debug prints errors in chat.
```

## Running the price feed (repo owner, one-time setup)

The app downloads `feed-us.json.gz` from this repo's **feed** release. The
[price feed workflow](.github/workflows/feed.yml) rebuilds it every hour using **your**
Blizzard API key, which stays in GitHub's encrypted secrets and never ships in the app.

1. The repository must be **public**, so friends' apps can download the feed without logging in.
2. Get a free API key: <https://develop.battle.net> → API Access → Create Client
   (any name, Redirect URL `http://localhost`, tick "I do not have a service URL").
3. On GitHub: **Settings → Secrets and variables → Actions → New repository secret**:
   - `BLIZZARD_CLIENT_ID`
   - `BLIZZARD_CLIENT_SECRET`
4. **Actions → price feed → Run workflow.** The first run takes a few minutes because it
   caches vendor prices and recipes. After that it runs every hour and a **feed** release
   appears.
5. To publish the app: create a tag such as `v1.2.0` and push it. The
   [release workflow](.github/workflows/release.yml) tests, builds `Gilded.exe` and the addon
   zip, and publishes the release.

### Reliable hourly updates

GitHub treats scheduled workflows as best effort and skips many runs on busy days, sometimes
for hours. The workflow tries every 15 minutes and only publishes when Blizzard has new data,
which helps. For a feed that updates every hour no matter what, have another machine start
the workflow. Any always-on box works (a homelab server, a Raspberry Pi, a NAS):

1. GitHub → **Settings → Developer settings → Personal access tokens → Fine-grained tokens →
   Generate new token**. Repository access: **Only select repositories → Gilded**.
   Permissions: **Actions: Read and write**. Nothing else.
2. On the always-on machine (Linux):
   ```bash
   echo 'PASTE_TOKEN_HERE' > ~/.gilded-token && chmod 600 ~/.gilded-token
   crontab -e
   ```
   and add this line (runs at :07 and :37 every hour):
   ```
   7,37 * * * * curl -fsS -X POST -H "Authorization: Bearer $(cat ~/.gilded-token)" -H "Accept: application/vnd.github+json" https://api.github.com/repos/aivarnit/Gilded/actions/workflows/feed.yml/dispatches -d '{"ref":"main"}'
   ```
Runs with nothing new finish in about a minute and publish nothing, so extra triggers are harmless.

EU players: add `eu` to the region list in `feed.yml`.
GitHub pauses scheduled workflows in a repo with no commits for 60 days. Re-enable the
workflow from the Actions tab if that happens.

## Advanced: fetch prices yourself (Python, your own key)

`GildedSync/gilded_sync.py` is the same fetcher the feed uses. It needs only the Python standard
library and talks only to `oauth.battle.net` and `*.api.blizzard.com`. To run it on your own PC
instead of using the app:

```
  a) Install Python 3 from https://www.python.org/downloads/
     (tick "Add python.exe to PATH" during setup).

  b) Get a free Blizzard API key:
     - Go to https://develop.battle.net and log in with your Battle.net account
     - API Access > Create Client
     - Any name (e.g. "Gilded"), Redirect URL: http://localhost
       Tick "I do not have a service URL", then Save
     - Copy the Client ID and Client Secret

  c) Double-click "Run Gilded Sync.bat" once. It creates GildedSync\config.json
     and stops. Open config.json in Notepad and fill in:
       client_id, client_secret
       region        "us" or "eu"
       ruleset_id    1 = PvP, 2 = Normal, 3 = Roleplay, 15 = Roleplay PvP
       addon_folder  where you installed the addon (default is the normal path)

  d) Double-click "Run Gilded Sync.bat" again. The first run takes a few minutes
     because it downloads vendor prices and recipes once and caches them. After
     that it refreshes every 60 minutes while the window is open. Blizzard
     updates the data about once an hour.

  e) In game, type /reload to load the newest prices (WoW only reads addon files
     at login or reload).

  f) Gilded picks each character's auction house from its ruleset and faction, and
     checks it against your scans. You can also pick it by hand in Settings (per
     character), or check it with /gilded house.
     Optional: put just that house id in config.json ("houses": [110]) to
     make syncs smaller and faster.

  Run it every time you play: put a shortcut to "Run Gilded Sync.bat" in your
  Startup folder (Win+R, type shell:startup).

  Never paste your client secret anywhere else or share config.json.


```

## Development

```bash
pip install lupa              # Lua 5.1 runtime for the addon tests
python tests/run_tests.py     # addon: scanning, flips, buying, crafting, ledger, tooltips, UI, AH tab
python tests/test_sync.py     # sync script and feed against a fake Blizzard API
go test ./app/                # app: feed download, Lua output, addon install, local server security
go run ./app                  # on Linux/macOS: runs headless and prints the UI address
GOOS=windows GOARCH=amd64 go build -ldflags "-H windowsgui" -o dist/Gilded.exe ./app
python package.py             # builds dist/Gilded-<version>.zip
```

`golang.org/x/sys` is pulled from its official GitHub mirror (see `go.mod`), so build with
`GOPROXY=direct`. The app icon and manifest are compiled into `app/rsrc_windows_amd64.syso`
(regenerate with [rsrc](https://github.com/akavel/rsrc):
`rsrc -manifest app/gilded.manifest -ico app/icon.ico -arch amd64 -o app/rsrc_windows_amd64.syso`).

`GildedSync/config.json` holds your Blizzard client secret and is gitignored. Never commit it.
