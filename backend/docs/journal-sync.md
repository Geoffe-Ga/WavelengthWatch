# How a device keeps a signed-in journal

For the watch app and Wavelength Goblin. The routes exist only while
`WAVELENGTH_JOURNAL=1`. How a request proves who is asking is in
[the backend README](../README.md#the-signed-in-journal).

## Changes

A journal is a list of changes that is only ever added to. A change is one of:

```json
{
  "kind": "put",
  "change_id": "7d0c…", "entry_id": "a31f…",
  "created_at": "2026-12-23T23:30:00.123-08:00",
  "utc_offset_minutes": -480,
  "curriculum_id": 4, "secondary_curriculum_id": null,
  "strategy_id": 17, "own_strategy_id": null,
  "initiated_by": "self"
}
{ "kind": "delete", "change_id": "91b2…", "entry_id": "a31f…" }
```

- `entry_id` is made once, when the check-in is logged, and never changes.
  `change_id` is made for each change, and stays the same however often that
  change is sent.
- **Compare IDs as UUIDs, never as text.** The server writes them in lowercase,
  and Swift's `uuidString` is in uppercase.
- A `put` is the whole entry as it should read from now on, both the first time
  and for a correction. Send every field again, or the correction empties it.
- `initiated_by` is `self` or `scheduled`. Left out, it becomes `self`, so a
  correction must send the entry's own. It can't be null.
- `created_at` is ISO 8601 with a `T` and a time zone. The server answers in UTC,
  with six digits after the second or none at all, so read both.
- Leave `utc_offset_minutes` empty when it isn't known. Never guess it.
- `curriculum_id` may be empty: a strategy logged on its own names no feeling, and
  neither do some old check-ins.

## Syncing

`POST /api/v2/journal/sync`

```json
{ "journal": null, "cursor": 0, "time_zone": "America/Los_Angeles", "changes": [] }
```

`journal` and `cursor` are the ones from the last answer, or `null` and 0 the
first time. Send at most 200 changes, oldest first. The watch sends its own
`time_zone`, for the days and hours of check-ins that don't say how far they were
from UTC. It may be left out, and a name the server doesn't know is ignored.

```json
{
  "journal": "5e0a…",
  "accepted": ["7d0c…"],
  "rejected": [{ "index": 1, "change_id": "91b2…", "reason": "bad_date" }],
  "changes": [{ "seq": 12, "source": "goblin", "kind": "put", "…": "…" }],
  "cursor": 12,
  "more": false
}
```

A device:

1. Sends its waiting changes, and forgets one only when its ID is in `accepted`.
2. Applies `changes` in order. A `put` replaces the entry. A `delete` removes it
   for good, and any later `put` for it is ignored. In a `delete`, every field
   from `created_at` on is null.
3. Applies its own waiting changes again on top. Its earlier changes come back in
   `changes`, and one of them can be older than a correction still waiting.
4. Saves `journal` and `cursor` together with what it applied.
5. Asks again while `more` is true.

When no answer arrives, send the same changes again. Nothing is stored twice.

The last correction the server receives is the one that shows. A delete wins
over everything, whenever it arrives.

## Strategies someone added

An entry that used one names it by `own_strategy_id`, never by the number that a
watch made up, and leaves `strategy_id` empty. The names travel in the same
request as the changes, beside them:

```json
{ "journal": "5e0a…", "cursor": 12, "changes": [], "strategies": [{
    "own_strategy_id": "c41d…", "strategy_id": null,
    "name": "Dog walk", "color": "Green", "phase_id": 2,
    "created_at": "2026-12-20T15:30:15Z", "changed_at": "2026-12-21T15:30:15Z",
    "archived": false
}] }
```

- Send the ones that were added or changed on this device and still wait, or `[]`
  for none, at most 500. Without `strategies` in the request, the answer says
  nothing of them.
- The answer has `strategies`, all of them as they stand, and
  `rejected_strategies`, each with its `index` and `reason`. One that was sent and
  isn't rejected waits no longer, unless it changed again since. Put the list in
  place of the device's copy, and then put back on top whatever still waits or was
  rejected, so that nothing is lost that the server doesn't have.
- While `more` is true, leave `strategies` out of the next request: once is enough.
- **After a restore (409), and before the first request in a new journal, every one
  the device has waits again**, archived ones too. Mark them before anything else.
  The list that comes back may be old or empty, and would otherwise replace them.
- `changed_at` is when the person last changed it. The latest one shows, in
  whatever order they arrive, so sending one again does no harm. Clocks differ, so
  give a change the later of now and just after the `changed_at` it replaces. One
  that was never changed, or from before the device kept this, has its
  `created_at` here.
- **Never leave out one that was removed. Send it with `archived` true**, which
  holds for good on every device. It keeps its name until the journal is erased,
  because an entry on any device may need it.
- The first version that sends these must also **correct what went out before**.
  Until then an entry with one of them went out without it, so send a `put` with a
  new `change_id` and its `own_strategy_id` for each such entry. Do so for one that
  still waits too: the server may have stored it, and its answer been lost.
- For one that the app used to offer and the person kept, give its number in
  `strategy_id`. Two watches may each have made an ID for it. The server keeps the
  first, so match these by `strategy_id`. Entries go on naming them by `strategy_id`.
  An `own_strategy_id` never comes to stand for another one.
- `color` is a mode's, as in the catalog. A name may have 60 characters as a person
  counts them. The server takes up to 480 code points, and makes any stretch of
  white space one space.
- The goblin reads and uses them, and may not change them.

`GET /api/v2/journal/strategies` returns the same list, as `{ "strategies": [] }`.

## A rejected change

The others in the request are still stored. Keep the change, show it, and don't
send it again as it is.

| `reason` | What it means |
| --- | --- |
| `malformed` | A part is missing, unknown or of the wrong kind. `change_id` may be null, so use `index` |
| `bad_date` | Before 2020, or more than a day ahead |
| `bad_offset` | Outside -720 to 840 minutes |
| `unknown_feeling`, `unknown_strategy` | Not in the catalog. Retired strategies are |
| `not_added_here` | The goblin may change only entries that it added, and no strategies |
| `unknown_entry` | The goblin asked to delete an entry that isn't there |
| `change_id_used` | That `change_id` belongs to another entry |
| `journal_full` | 50,000 entries, deleted ones included, or four times as many changes. Deleting an entry that is there always fits |
| `bad_name` | Empty, longer than 480 code points, or not something that can be shown |
| `unknown_color`, `unknown_phase` | Not in the catalog |
| `strategies_full` | 500 strategies, archived ones included. Changing one still fits |

## Other answers

| Status | What a device does |
| --- | --- |
| 401 | Asks the person to sign in again, and keeps everything |
| 403 | This sign-in may only read |
| 400, 422 | The request itself can't be read. Nothing was stored, and sending it again won't help |
| 409 | The journal was put back from a backup. See below |
| 410 | This device's copy is of another journal: it was erased, or someone else has signed in. Stop, and ask the person before sending anything |
| 413 | More than 200 changes or 500 strategies. Send fewer |
| 500 | Nothing was stored. Tries again later |
| 429, 503 | Waits as long as `Retry-After` says, then sends the same again |

## After a restore (409)

A backup can lack changes that a device was told were stored. So a restore gives
every journal a new ID, and the next sync answers 409. The device then:

1. Reads the whole journal with `journal` null and `cursor` 0, sending nothing.
2. Sends a `put` with a new `change_id` for each entry in its own copy that the
   server doesn't have, and then its waiting changes.

## Reading the journal as it stands

`GET /api/v2/journal/entries?from=&to=&limit=50&before=`

```json
{
  "time_zone": "America/Los_Angeles",
  "entries": [{
    "entry_id": "a31f…", "added_by": "watch",
    "created_at": "2026-12-24T07:30:00.123000Z", "utc_offset_minutes": -480,
    "curriculum_id": 4, "secondary_curriculum_id": null,
    "strategy_id": 17, "own_strategy_id": null, "initiated_by": "self"
  }],
  "more": false
}
```

Newest check-in first, without deleted entries. `limit` runs from 1 to 200.
`from` is included, `to` is not, and both must say their time zone. For the next
page, give `before` the last `entry_id` you have. If that entry has been deleted
since, the answer is 404: start again from the first page. `added_by` is `watch`
or `goblin`. `time_zone` is the last one that the watch sent, for entries that don't
say how far they were from UTC. It is null until the first sync, and UTC until
the watch has sent one.

`GET /api/v2/journal/entries/{entry_id}` returns `time_zone` and that one `entry`,
in the same form, for a device that corrects an entry without a copy of its own.
It answers 404 for an entry that was deleted or never was.

## The history

`GET /api/v2/journal/history?days=365`, from 7 to 730 days, today included.

The numbers are worked out as the watch app's `LocalAnalyticsCalculator` does.
`tests/fixtures/history-parity.json` holds made-up check-ins with the answers, and
both the server's tests and the watch's have to match them.

- `empty` is true for a journal with nothing in it, and then only `time_zone`
  comes with it.
- `overview.all_time`, `last_check_in` and the two streaks cover the whole
  journal. Everything else covers `from` to `to`.
- `medicinal_ratio` is null when no check-in in that stretch named a feeling.
  `medicinal_ratio_before` is the same for the stretch of equal length before.
- `days` lists only days with a check-in, oldest first. `phase_id` is the day's
  most common phase, or null on a tie.
- `modes` and `phases` always list all of them, in wavelength order.
- `feelings` counts a check-in's second feeling too. Everything else counts only
  the first.
- A strategy that someone added is counted in `self_care.own` and never named.
- `hours` has 24 counts, starting at midnight.

## Taking a journal away

`GET /api/v2/journal/export` returns what the server holds, as a file: `entries`
as they stand, with each feeling's name, mode, phase and dosage and each
strategy's name written out, someone's own too, every one of the `changes`, with
when it was received, and `own_strategies`. Only the IDs that the server uses for
the account itself are left out. At most five a minute, and then 429.

`DELETE /api/v2/journal` removes the account and everything in it at once, and
answers 204, also when there is nothing there. It can't be undone, so ask twice.
Only the watch's sign-in may do it.

Another device that syncs afterwards with the journal it had gets 410, and its
changes are not stored. It must ask the person before it sends anything as a new
journal. One case can't be told apart: a device whose very first sync got no
answer, and that sends it again after another device erased the journal. So a
device should ask for `journal` with an empty first sync before it sends anything.

What a deleted entry said is removed 30 days after the delete. The delete stays,
as random IDs, where it came from and a date, so that a device that has been away for months
can't bring the entry back.
