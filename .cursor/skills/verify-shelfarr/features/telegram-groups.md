# Telegram groups

An admin pauses, resumes, and deletes one approved Telegram group from Settings. Each action starts from a new visit of Integrations.

## Sub-features

- `telegram-groups-open` shows the approved Book Club row.
- `telegram-groups-pause` pauses Book Club.
- `telegram-groups-resume` shows Book Club as authorized again.
- `telegram-groups-delete` removes the Book Club row.

## How to get to it (user POV)

- Choose `Admin`, then `Settings`, then `Integrations`.
- Open `$BASE/admin/settings#integrations` after signing in.

## Driving it with the browser

Preconditions:

- The sign-in recipe in [sign-in.md](./sign-in.md) has succeeded in this browser.
- The viewport is 1280 by 900.
- Use the disposable app and database from the launch recipe. The approved test group must already exist with title `Book Club` and chat id `-100999`.
- Match both the title and the chat id before acting. If that row is missing, stop and report `Book Club` (`-100999`).

- **Open Integrations.** Load `$BASE/admin/settings#integrations` and wait for `Telegram Group Authorization`. Find the `Book Club` row with chat id `-100999` and confirm it reads `Authorized`.
- **Pause.** Click `Pause Book Club` within that row. Wait for `Telegram group paused: Book Club`.
- **Resume.** Reopen Integrations, find the same row by chat id, and confirm it reads `Paused`. Click `Resume Book Club` in that row and wait for `Telegram group resumed: Book Club`.
- **Delete.** Reopen Integrations, find the same row by chat id, and confirm it reads `Authorized`. Click `Delete Book Club` in that row, confirm if prompted, and wait for `Telegram group removed: Book Club`.
- **Confirm the row is gone.** Reopen Integrations and confirm that no row has chat id `-100999`.
- **Proof.** Run `ruby "$WT/.cursor/skills/verify-shelfarr/drive.rb" shot --state "$STATE" --path "$EVIDENCE/telegram-groups-deleted.png"`. The PNG shows `Telegram Group Authorization` without the Book Club row.

## Gotchas

- Locate controls in the matching row after each visit. The `drive.rb click` command searches by label across the page, so use row-scoped browser interaction for these actions.
- Leave other group rows alone, including any with the same title.
- The pairing code field is a different example. Do not type a code, and do not submit `Authorize Group`.
- The tab labels are Search, Downloads, Integrations, Queue & System, and Security. Leave that order.
- Below 1024px the Admin link is inside `Toggle navigation menu`. Keep the 1280 by 900 viewport.
