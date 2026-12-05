# Android / Termux secondary-backup runbook

## Purpose and boundary

The Android/Termux/PRoot environment is a **secondary encrypted-copy endpoint only**. It is not a PostgreSQL restoration host and must not be used for a full Supabase restore. Do not add Docker or Podman to PRoot merely to force that role; disposable Supabase restore tests belong on the approved GitHub Actions runner.

## Backup handling

- Keep original photos and videos read-only. Copy them into an archive; never move, rename, delete, or recompress the originals in place.
- Build archives as a stream (tar + low-priority compression + age encryption) so an unencrypted intermediate archive is not written to shared storage.
- Prompt for the passphrase locally on the device. Never pass it through chat, shell history, command-line arguments, logs, GitHub Actions, or this repository.
- Verify age authentication, archive readability, and a SHA-256 checksum before declaring a backup complete.
- Store only encrypted database dumps and encrypted media archives in shared storage. Keep recovery material separate from the archive and document how to restore the key without embedding it in this repository.
- Exclude app-private Android data/OBB paths unless an explicitly reviewed export mechanism is available. Report this boundary; do not claim a complete phone backup.

## Shizuku and package management

- Use only the official Shizuku-exported rish and rish_shizuku.dex.
- Keep them in Termux private storage with restrictive permissions. Set RISH_APPLICATION_ID=com.termux and RISH_PRESERVE_ENV=0.
- Before package operations, require rish -c id to return Android shell UID 2000. A timeout is a failed preflight, not authorization.
- Keep the exact user-approved app allowlist private. Do not commit package inventories, installed-app lists, app data, account identifiers, or sensitive-app holds to a public repository.
- Use package-manager uninstall only for reviewed third-party packages. Never bulk-remove system/launcher/telephony/input/Play Services components.
- Hold authenticators, identity apps, banking apps, password managers, wallets and recovery apps until local data/recovery is confirmed.

## Battery and performance

- Application software cannot restore battery chemistry or regenerate worn capacity. Use a lightweight monitor for temperature, memory, storage and visible process state; do not claim that it repairs the battery.
- Avoid continuous polling, CPU stress tests and unnecessary wake locks. Run maintenance with low priority and one worker where possible.
- Do not kill processes blindly. Android restricts process visibility for unprivileged apps; report the scope of every process audit.
- Preserve Termux:Boot and only the explicitly approved background services. Configure MIUI autostart and battery restrictions manually where Android requires user interaction.

## Security and privacy

- A locked bootloader, verified boot and file-based encryption improve the baseline but do not compensate for an end-of-support Android build.
- A non-root Termux audit cannot certify that the whole device is free of spyware, malware or backdoors. Use Play Protect/OEM scanning and, for higher assurance, a supported device with current security patches.
- Desktop Commander Remote is an explicitly authorized cloud relay. Its OAuth/TLS channel is a trust boundary: commands run locally with Termux-user permissions, while remote calls/results transit the relay. Keep its credentials private and run it only when needed.
- Keep device-specific inventories, logs, passphrases, keys and backup manifests outside this public repository.

## NeoTech project rules

- Maintain a strict 0€ ceiling across runners, APIs, tools, storage, models and plugins. Check included quotas and overage behavior before use.
- GitHub Actions is an ephemeral executor for tests and a disposable local Supabase stack, not a persistent restoration environment and not a production restore target.
- Prisma Postgres is reserved for PostgreSQL-only laboratory work.
- No production writes, deployments, credential rotation, bucket changes or data deletion without a separate explicit approval.
