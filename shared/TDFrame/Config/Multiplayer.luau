-- Multiplayer: framework-wide opt-in flag for the multiplayer subsystem.
-- Every multiplayer system (PlayerRegistry, RemoteEntityManager, the GameManager
-- wiring, and init_server) checks Enabled and no-ops entirely when false, so the
-- single-player experience is byte-for-byte identical with the flag off.
--
-- Default true during build-out for development/testing. Flip to false to ship a
-- purely single-player build.
return {
	Enabled = true,
}
