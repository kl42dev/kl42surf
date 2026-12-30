> **WSurf 0.2.9 archive.** Never use this operator tool to migrate to kl42 Surf. It targets a different application, signing team and container. See [manual migration](../../docs/manual-migration.md).

## Offline fixtures

This copy retains the original format tests and the local bridge self-test. The old signing and live transfer commands were removed because they address WSurf’s container and profiles. The [original operator guide](https://github.com/wsagency/wsurf/blob/7d24ed6c175189a9b70848e950cf6be8bc7e46f1/Tools/CloudKitMigration/README.md) is archived with WSurf.

Use `python3 -I -B Tools/CloudKitMigration/test_migration.py` for the synthetic checkpoint tests. Run `python3 -I -B Tools/CloudKitMigration/build.py self-test` under the Pro lock for the Swift bridge.
