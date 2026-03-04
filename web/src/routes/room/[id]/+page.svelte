<script>
	import { page } from '$app/state';
	import { goto } from '$app/navigation';
	import { onMount } from 'svelte';
	import { join, leave, cleanup, toggleMic, toggleCamera } from '$lib/webrtc.js';
	import { listPeers, updatePeer } from '$lib/api.js';
	import { localStream, remoteStreams, micEnabled, camEnabled, joined, error } from '$lib/stores.js';

	let roomId = $derived(decodeURIComponent(page.params.id));
	let localVideoEl = $state(null);
	let peerId = $state('');
	let displayName = $state('');
	let previewStream = $state(null);
	let joining = $state(false);
	let rosterOpen = $state(true);
	let handRaised = $state(false);
	let meetingTime = $state('');
	let copiedLink = $state(false);

	let micOn = $state(true);
	let camOn = $state(true);
	let currentLocalStream = $state(null);
	let currentRemoteStreams = $state(new Map());
	let isJoined = $state(false);
	let errorMsg = $state(null);
	let participants = $state([]);

	let pollTimer = null;
	let clockTimer = null;

	onMount(() => {
		peerId = 'peer-' + Math.random().toString(36).slice(2, 8);
		displayName = `Guest ${Math.random().toString(36).slice(2, 4).toUpperCase()}`;

		const unsubs = [
			localStream.subscribe((s) => {
				currentLocalStream = s;
			}),
			remoteStreams.subscribe((m) => {
				currentRemoteStreams = new Map(m);
			}),
			joined.subscribe((j) => {
				isJoined = j;
			}),
			error.subscribe((e) => {
				errorMsg = e;
			})
		];

		startClock();
		startPreview();

		return () => {
			unsubs.forEach((u) => u());
			stopClock();
			stopPolling();
			if (!isJoined) stopPreview();
			cleanup();
		};
	});

	$effect(() => {
		const stream = currentLocalStream || previewStream;
		if (localVideoEl && stream) localVideoEl.srcObject = stream;
	});

	function startClock() {
		meetingTime = new Date().toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' });
		clockTimer = setInterval(() => {
			meetingTime = new Date().toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' });
		}, 1000);
	}

	function stopClock() {
		if (clockTimer !== null) {
			clearInterval(clockTimer);
			clockTimer = null;
		}
	}

	async function startPreview() {
		try {
			previewStream = await navigator.mediaDevices.getUserMedia({ audio: true, video: true });
		} catch {
			try {
				previewStream = await navigator.mediaDevices.getUserMedia({ audio: true, video: false });
			} catch {
				previewStream = null;
			}
		}
	}

	function stopPreview() {
		if (previewStream) {
			previewStream.getTracks().forEach((t) => t.stop());
			previewStream = null;
		}
	}

	function togglePreviewMic() {
		if (isJoined) {
			const enabled = toggleMic();
			micOn = enabled;
			micEnabled.set(enabled);
			syncMyState();
			return;
		}
		const track = previewStream?.getAudioTracks?.()[0];
		if (!track) return;
		track.enabled = !track.enabled;
		micOn = track.enabled;
	}

	function togglePreviewCam() {
		if (isJoined) {
			const enabled = toggleCamera();
			camOn = enabled;
			camEnabled.set(enabled);
			syncMyState();
			return;
		}
		const track = previewStream?.getVideoTracks?.()[0];
		if (!track) return;
		track.enabled = !track.enabled;
		camOn = track.enabled;
	}

	async function enterMeeting() {
		if (!displayName.trim()) return;
		joining = true;
		await join(roomId, peerId, displayName.trim(), previewStream);
		joining = false;
		if (isJoined) {
			previewStream = null;
			startPolling();
			syncMyState();
		}
	}

	function startPolling() {
		stopPolling();
		pollParticipants();
		pollTimer = setInterval(pollParticipants, 2000);
	}

	function stopPolling() {
		if (pollTimer !== null) {
			clearInterval(pollTimer);
			pollTimer = null;
		}
	}

	async function pollParticipants() {
		try {
			const data = await listPeers(roomId);
			participants = data.peers || [];
		} catch {
			participants = [];
		}
	}

	async function handleLeave() {
		await leave();
		goto('/');
	}

	async function syncMyState() {
		if (!isJoined) return;
		await updatePeer(roomId, peerId, {
			displayName: displayName.trim(),
			handRaised: handRaised,
			micEnabled: micOn,
			camEnabled: camOn
		}).catch(() => {});
	}

	async function copyInvite() {
		const url = window.location.href;
		try {
			await navigator.clipboard.writeText(url);
			copiedLink = true;
			setTimeout(() => {
				copiedLink = false;
			}, 1400);
		} catch {}
	}

	function setStream(node, stream) {
		node.srcObject = stream;
		return {
			update(nextStream) {
				node.srcObject = nextStream;
			}
		};
	}

	function participantById(id) {
		return participants.find((p) => p.id === id);
	}
</script>

{#if !isJoined}
	<div class="prejoin-shell">
		<div class="preview-card">
			<div class="preview-video-wrap">
				<video bind:this={localVideoEl} autoplay playsinline muted></video>
				{#if !camOn}
					<div class="video-off">Camera is off</div>
				{/if}
			</div>
			<div class="prejoin-controls">
				<button class="chip" class:off={!micOn} onclick={togglePreviewMic}>{micOn ? 'Mic On' : 'Mic Off'}</button>
				<button class="chip" class:off={!camOn} onclick={togglePreviewCam}>{camOn ? 'Cam On' : 'Cam Off'}</button>
			</div>
		</div>

		<div class="join-card">
			<div class="kicker">Ready to join?</div>
			<h1>{roomId}</h1>
			<p>Check your audio/video, set your name, then enter the meeting.</p>
			<input type="text" bind:value={displayName} placeholder="Your display name" />
			<div class="join-actions">
				<button class="enter" onclick={enterMeeting} disabled={joining || !displayName.trim()}>
					{joining ? 'Joining...' : 'Join Now'}
				</button>
				<button class="back" onclick={() => goto('/')}>Back</button>
			</div>
			{#if errorMsg}
				<div class="error-banner">{errorMsg}</div>
			{/if}
		</div>
	</div>
{:else}
	<div class="room-shell">
		<header class="top-bar">
			<div>
				<h2>{roomId}</h2>
				<div class="meta">{meetingTime} · {participants.length || 1} participant{(participants.length || 1) !== 1 ? 's' : ''}</div>
			</div>
			<div class="top-actions">
				<button class="roster-btn" onclick={copyInvite}>{copiedLink ? 'Copied' : 'Copy Link'}</button>
				<button class="roster-btn" onclick={() => (rosterOpen = !rosterOpen)}>{rosterOpen ? 'Hide people' : 'Show people'}</button>
			</div>
		</header>

		<div class="meeting-body">
			<div class="video-grid" class:wide={!rosterOpen}>
				<div class="video-tile local">
					<video bind:this={localVideoEl} autoplay playsinline muted></video>
					<div class="tile-label">
						{displayName} (You){handRaised ? ' ✋' : ''}{!micOn ? ' 🔇' : ''}{!camOn ? ' 📷' : ''}
					</div>
				</div>
				{#each [...currentRemoteStreams.entries()] as [id, info] (id)}
					{@const st = participantById(info.peerId)}
					<div class="video-tile">
						<video autoplay playsinline use:setStream={info.stream}></video>
						<div class="tile-label">
							{info.displayName || 'Participant'}{st?.handRaised ? ' ✋' : ''}{st?.micEnabled === false ? ' 🔇' : ''}{st?.camEnabled === false ? ' 📷' : ''}
						</div>
					</div>
				{/each}
			</div>

			{#if rosterOpen}
				<aside class="roster">
					<h3>People</h3>
					{#if participants.length === 0}
						<div class="muted">Loading participants...</div>
					{:else}
						{#each participants as p}
							<div class="person">
								<div>
									<div class="name">{p.displayName}</div>
									<div class="role">{p.id === peerId ? 'You' : 'Participant'}</div>
								</div>
								<div class="media-bits">{p.handRaised ? '✋ ' : ''}{p.micEnabled ? '🎤' : '🔇'} {p.camEnabled ? '📹' : '📷'} · P:{p.producers} C:{p.consumers}</div>
							</div>
						{/each}
					{/if}
				</aside>
			{/if}
		</div>

		<footer class="bottom-bar">
			<button class="ctrl" class:off={!micOn} onclick={togglePreviewMic}>{micOn ? 'Mute' : 'Unmute'}</button>
			<button class="ctrl" class:off={!camOn} onclick={togglePreviewCam}>{camOn ? 'Camera Off' : 'Camera On'}</button>
			<button class="ctrl" class:active={handRaised} onclick={() => { handRaised = !handRaised; syncMyState(); }}>{handRaised ? 'Lower Hand' : 'Raise Hand'}</button>
			<button class="ctrl leave" onclick={handleLeave}>Leave</button>
		</footer>
	</div>
{/if}

<style>
	.prejoin-shell,
	.room-shell {
		min-height: 100vh;
	}

	.prejoin-shell {
		display: grid;
		grid-template-columns: 1.4fr 1fr;
		gap: 24px;
		padding: 28px;
	}

	.preview-card,
	.join-card,
	.top-bar,
	.roster,
	.bottom-bar {
		background: var(--surface);
		border: 1px solid var(--line);
		border-radius: 16px;
	}

	.preview-card {
		padding: 18px;
		display: flex;
		flex-direction: column;
		gap: 14px;
	}

	.preview-video-wrap {
		position: relative;
		aspect-ratio: 16 / 9;
		border-radius: 14px;
		overflow: hidden;
		background: #0c0f16;
	}

	.preview-video-wrap video {
		width: 100%;
		height: 100%;
		object-fit: cover;
		transform: scaleX(-1);
	}

	.video-off {
		position: absolute;
		inset: 0;
		display: grid;
		place-items: center;
		background: rgba(8, 11, 18, 0.8);
		color: var(--muted);
	}

	.prejoin-controls,
	.join-actions {
		display: flex;
		gap: 10px;
	}

	.chip {
		padding: 10px 14px;
		border-radius: 999px;
		background: var(--surface-2);
		color: var(--text);
	}

	.chip.off {
		background: #4a2b2d;
		color: #ffd4d4;
	}

	.join-card {
		padding: 28px;
		display: flex;
		flex-direction: column;
		gap: 12px;
	}

	.kicker {
		font-size: 12px;
		text-transform: uppercase;
		letter-spacing: 0.08em;
		color: var(--accent-2);
	}

	.join-card h1 {
		font-size: 30px;
	}

	.join-card p {
		color: var(--muted);
		line-height: 1.45;
	}

	.join-card input {
		padding: 12px 14px;
		background: #0f1520;
		color: var(--text);
		border: 1px solid var(--line);
		border-radius: 12px;
	}

	.enter,
	.back,
	.roster-btn,
	.ctrl {
		padding: 10px 14px;
		border-radius: 11px;
	}

	.enter {
		background: linear-gradient(120deg, var(--accent), var(--accent-2));
		color: #0b1320;
		font-weight: 700;
	}

	.back,
	.roster-btn,
	.ctrl {
		background: var(--surface-2);
		color: var(--text);
	}

	.enter:disabled {
		opacity: 0.6;
		cursor: not-allowed;
	}

	.error-banner {
		background: #432021;
		color: #ffb5b4;
		padding: 10px 12px;
		border-radius: 10px;
	}

	.room-shell {
		display: grid;
		grid-template-rows: auto 1fr auto;
		gap: 12px;
		padding: 12px;
	}

	.top-bar {
		padding: 14px 16px;
		display: flex;
		justify-content: space-between;
		align-items: center;
	}

	.top-actions {
		display: flex;
		gap: 8px;
	}

	.top-bar h2 {
		font-size: 18px;
	}

	.meta {
		font-size: 13px;
		color: var(--muted);
	}

	.meeting-body {
		display: grid;
		grid-template-columns: 1fr 320px;
		gap: 12px;
	}

	.video-grid {
		display: grid;
		gap: 10px;
		grid-template-columns: repeat(auto-fit, minmax(270px, 1fr));
	}

	.video-grid.wide {
		grid-column: 1 / -1;
	}

	.video-tile {
		position: relative;
		border-radius: 14px;
		overflow: hidden;
		aspect-ratio: 16 / 9;
		background: #0c0f16;
		border: 1px solid var(--line);
	}

	.video-tile video {
		width: 100%;
		height: 100%;
		object-fit: cover;
	}

	.video-tile.local video {
		transform: scaleX(-1);
	}

	.tile-label {
		position: absolute;
		left: 8px;
		bottom: 8px;
		background: rgba(0, 0, 0, 0.55);
		padding: 5px 9px;
		font-size: 12px;
		border-radius: 8px;
	}

	.roster {
		padding: 14px;
		display: flex;
		flex-direction: column;
		gap: 10px;
		overflow: auto;
	}

	.roster h3 {
		font-size: 14px;
		color: var(--muted);
		text-transform: uppercase;
		letter-spacing: 0.08em;
	}

	.person {
		display: flex;
		justify-content: space-between;
		align-items: center;
		padding: 10px;
		border-radius: 10px;
		background: var(--surface-2);
	}

	.name {
		font-weight: 600;
	}

	.role,
	.muted,
	.media-bits {
		font-size: 12px;
		color: var(--muted);
	}

	.bottom-bar {
		padding: 12px;
		display: flex;
		justify-content: center;
		gap: 10px;
	}

	.ctrl.off,
	.ctrl.leave {
		background: #4a2b2d;
		color: #ffd4d4;
	}

	.ctrl.active {
		background: #1e4034;
		color: #bcf2de;
	}

	@media (max-width: 980px) {
		.prejoin-shell {
			grid-template-columns: 1fr;
		}

		.meeting-body {
			grid-template-columns: 1fr;
		}
	}
</style>
