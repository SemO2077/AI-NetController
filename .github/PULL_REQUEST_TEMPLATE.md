## Summary
Describe the changes and the affected component(s) (`packages/ainet_core/`, `apps/host/daemon/`, `apps/host/desktop_ui/`, `apps/mobile/`, `apps/web/`, `native/win/`, `packages/ainet_cli/`, `docs/`).

## Checklist
- [ ] Protocol / opcode changes remain consistent across Dart (`ainet_core`, `ainet_host`, `apps/mobile`), C++20 (`ainet_native`), and TypeScript (`apps/web/`) (`docs/PROTOCOL.md`)
- [ ] No hardcoded secrets, PINs, or unauthenticated control routes introduced
- [ ] `dart analyze && dart test` passes for affected Dart packages (`packages/ainet_core`, `apps/host/daemon`, `packages/ainet_cli`)
- [ ] `npm run lint`, `npm test`, and `npm run build` pass (`apps/web/`)
- [ ] `flutter analyze` and `flutter test` pass (`apps/host/desktop_ui/`, `apps/mobile/`, when applicable)
- [ ] Documentation or release notes updated if behavior changed
