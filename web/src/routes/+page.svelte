<script>
	import { goto } from '$app/navigation';
	import { listRooms } from '$lib/api.js';
	import { onMount } from 'svelte';

	let roomName = $state('');
	let rooms = $state([]);
	let loading = $state(false);
	let refreshedAt = $state('');

	onMount(() => {
		fetchRooms();
		const interval = setInterval(fetchRooms, 5000);
		return () => clearInterval(interval);
	});

	async function fetchRooms() {
		loading = true;
		try {
			const data = await listRooms();
			rooms = data.rooms || [];
			refreshedAt = new Date().toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' });
		} catch {
			rooms = [];
		} finally {
			loading = false;
		}
	}

	function joinRoom() {
		const id = roomName.trim();
		if (!id) return;
		goto(`/room/${encodeURIComponent(id)}`);
	}

	function useQuickRoom(prefix) {
		roomName = `${prefix}-${Math.random().toString(36).slice(2, 7)}`;
	}

	function handleKeydown(e) {
		if (e.key === 'Enter') joinRoom();
	}
</script>

<div class="landing-shell">
	<div class="hero-panel">
		<div class="badge">Zig SFU Meeting</div>
		<h1>Meet-style calls on your own media server</h1>
		<p>
			Low-latency routing, live rooms, and browser-native WebRTC. Create a room and start conferencing.
		</p>

		<div class="join-form">
			<input
				type="text"
				placeholder="Enter meeting code"
				bind:value={roomName}
				onkeydown={handleKeydown}
			/>
			<button class="primary" onclick={joinRoom} disabled={!roomName.trim()}>
				Join Meeting
			</button>
		</div>

		<div class="quick-actions">
			<button class="ghost" onclick={() => useQuickRoom('standup')}>Quick Standup</button>
			<button class="ghost" onclick={() => useQuickRoom('demo')}>Client Demo</button>
			<button class="ghost" onclick={() => useQuickRoom('team')}>Team Room</button>
		</div>
	</div>

	<div class="rooms-panel">
		<div class="rooms-head">
			<h2>Live Rooms</h2>
			<span>{loading ? 'Refreshing...' : `Updated ${refreshedAt || 'just now'}`}</span>
		</div>
		{#if rooms.length === 0}
			<div class="empty">No active rooms yet.</div>
		{:else}
			<div class="rooms-list">
				{#each rooms as room}
					<button class="room-item" onclick={() => goto(`/room/${encodeURIComponent(room.id)}`)}>
						<div>
							<div class="room-name">{room.id}</div>
							<div class="room-meta">{room.peers} participant{room.peers !== 1 ? 's' : ''}</div>
						</div>
						<span class="join-label">Join</span>
					</button>
				{/each}
			</div>
		{/if}
	</div>
</div>

<style>
	.landing-shell {
		min-height: 100vh;
		display: grid;
		grid-template-columns: 1.3fr 1fr;
		gap: 20px;
		padding: 28px;
	}

	.hero-panel,
	.rooms-panel {
		background: var(--surface);
		border: 1px solid var(--line);
		border-radius: 18px;
	}

	.hero-panel {
		padding: 36px;
		display: flex;
		flex-direction: column;
		gap: 16px;
	}

	.badge {
		align-self: flex-start;
		padding: 6px 10px;
		background: var(--surface-2);
		border-radius: 999px;
		font-size: 12px;
		color: var(--accent);
		letter-spacing: 0.06em;
		text-transform: uppercase;
	}

	h1 {
		font-size: 42px;
		line-height: 1.12;
		max-width: 14ch;
	}

	p {
		color: var(--muted);
		max-width: 52ch;
		line-height: 1.5;
	}

	.join-form {
		display: grid;
		grid-template-columns: 1fr auto;
		gap: 10px;
		margin-top: 8px;
	}

	.join-form input {
		padding: 14px 16px;
		border-radius: 12px;
		border: 1px solid var(--line);
		background: #0f1520;
		color: var(--text);
	}

	.primary {
		padding: 12px 18px;
		border-radius: 12px;
		font-weight: 700;
		background: linear-gradient(120deg, var(--accent), var(--accent-2));
		color: #081321;
	}

	.primary:disabled {
		opacity: 0.5;
		cursor: not-allowed;
	}

	.quick-actions {
		display: flex;
		flex-wrap: wrap;
		gap: 10px;
	}

	.ghost {
		background: var(--surface-2);
		color: var(--text);
		padding: 10px 14px;
		border-radius: 999px;
	}

	.rooms-panel {
		padding: 20px;
		display: flex;
		flex-direction: column;
		gap: 14px;
	}

	.rooms-head {
		display: flex;
		justify-content: space-between;
		align-items: center;
	}

	.rooms-head h2 {
		font-size: 18px;
	}

	.rooms-head span,
	.empty,
	.room-meta {
		color: var(--muted);
		font-size: 13px;
	}

	.rooms-list {
		display: flex;
		flex-direction: column;
		gap: 8px;
	}

	.room-item {
		display: flex;
		justify-content: space-between;
		align-items: center;
		text-align: left;
		padding: 12px;
		border-radius: 12px;
		background: var(--surface-2);
		color: var(--text);
	}

	.room-name {
		font-weight: 700;
	}

	.join-label {
		font-size: 12px;
		padding: 4px 8px;
		border-radius: 999px;
		background: #273850;
		color: #b8deff;
	}

	@media (max-width: 980px) {
		.landing-shell {
			grid-template-columns: 1fr;
		}
	}
</style>
