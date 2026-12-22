# Changelog

### Unreleased (fork)
- `sync --follow` re-reads recent messages, so ones that KakaoTalk stores late or changes are no longer missed
- `sync --since-log-id <id>` without `--follow` prints the stored messages after that ID and exits
- `sync` follows a replaced database file and exits with an error when polling keeps failing or the account changes
- Failed webhook batches are retried in order instead of dropped
- Open-chat sender names are resolved
- `send` verifies the opened chat's title and focus, sends keys only to KakaoTalk, and confirms delivery
- `send --me` finds the self-chat in KakaoTalk 26.x, where its badge is gone, and brings KakaoTalk to the front before pressing keys
- `harvest` pairs rows with chats by name or preview instead of position
- Database selection prefers the most recently used account; `auth --refresh` ignores the cached user ID
- `messages --chat` refuses ambiguous names; an invalid `--since` is an error
- `query` prints NULL as `null` and BLOBs as Base64; a failed read is an error instead of a short result
- `chats` reports the types `open`, `channel` and `memo`
- `--version` reports 0.6.0

### v0.5.0 - Chat Harvest (Phase 4)
- `harvest` command: bulk-capture chat display names and load message history
- Vision framework OCR to locate "View Previous Chats" button
- CGEvent-based clicking for reliable UI interaction
- CGWindow API for paywall popup detection
- Auto-dismiss Talk Drive Plus paywall dialogs
- MetadataStore: persistent chatId → displayName at `~/.kakaocli/metadata.json`
- `query` command: raw read-only SQL queries against the decrypted database

### v0.4.1 - Robust Auto-Login
- Fix credential storage: switch from Security framework to `security` CLI
- Fix state detection: use status bar menu when AX window is not visible
- Fix login transition: non-aggressive polling avoids interfering with login flow

### v0.4.0 - App Lifecycle & Login (Phase 3.5)
- `login` command: store/check/clear credentials (macOS Keychain)
- AppLifecycle: auto-launch KakaoTalk, auto-login via AX automation
- `ensureReady()` called before all send operations

### v0.3.0 - Agent Integration (Phase 3)
- `sync` command with `--follow` for real-time NDJSON message streaming
- Webhook support: `--webhook <url>` POSTs new message batches
- AGENTS.md: AI agent integration instructions

### v0.2.0 - UI Automation (Phase 2)
- Send messages via macOS Accessibility API
- `send` command with chat name matching
- `--me` flag for self-chat (나와의 채팅) via badge detection
- `inspect` command to dump UI element tree

### v0.1.0 - Database Reader (Phase 1)
- SQLCipher database decryption (PBKDF2-SHA256, cipher_default_compatibility=3)
- Auto-detect device UUID, user ID, container path
- `auth`, `chats`, `messages`, `search`, `schema`, `status` commands
- JSON output for all read commands
