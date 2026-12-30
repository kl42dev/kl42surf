# Moving selected data from WSurf to kl42 Surf

kl42 Surf installs alongside WSurf. It has an independent app identity, local data directory, Keychain items and iCloud container. Existing WSurf sessions and private windows belong to WSurf.

1. Keep WSurf installed. Wait for a signed kl42 Surf build with verified domain association and vault unlock. Start on one Mac with kl42 Surf Sync off.
2. If you already have an HTML bookmark export, import it from Settings → General in kl42 Surf. Save any remaining links manually.
3. For each vault you want to move, use the encrypted backup option in WSurf. Keep the backup password separately. Never post a file or its password in a support request.
4. Create and unlock a fresh vault in kl42 Surf. Use **Import a vault backup** with the `.wsurfvault` file. Review entries and duplicates before accepting. Keep the old vault intact. Check a sample of logins, codes and any passkeys you rely on after relaunch. Hardware-bound and system-managed credentials can require separate setup.
5. Sign in to sites again, reconnect providers, reinstall extensions and pair external MCP clients as needed. The MCP entry is `kl42surf`. The existing `wsurf` entry remains separate.
6. Only after verification, enable the categories you want to sync in kl42 Surf. Verify them on the next Mac before importing anything there.

A vault backup does not migrate open tabs, browsing history, site cookies, browser profiles or iCloud state. Do not copy Application Support databases, replace Keychain items, remove sync markers or run the historical WSurf CloudKit transfer. Stop on any conflict and retain the original installation and encrypted backup.
