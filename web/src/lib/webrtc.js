import * as api from './api.js';
import { localStream, remoteStreams, joined, error } from './stores.js';
import { get } from 'svelte/store';

/** @type {RTCPeerConnection|null} */
let pc = null;
/** @type {number|null} */
let pollTimer = null;
/** @type {Set<number>} */
let consumedProducers = new Set();
/** @type {string} */
let currentRoomId = '';
/** @type {string} */
let currentPeerId = '';
/** @type {number[]} */
let myProducerIds = [];
/** @type {boolean} */
let hasJoinedRoom = false;
/** @type {number} - incremented on each join to detect stale async continuations */
let joinSession = 0;
/** @type {{audio: Array<{peerId: string, displayName: string}>, video: Array<{peerId: string, displayName: string}>}} */
let expectedRemoteMeta = { audio: [], video: [] };

const RTC_CONFIG = {
	iceServers: [],
	iceTransportPolicy: 'all',
	bundlePolicy: 'max-bundle',
	rtcpMuxPolicy: 'require'
};

/**
 * Join a room: get media, register peer, produce, consume existing, negotiate SDP.
 */
export async function join(roomId, peerId, displayName, preferredStream = null) {
	// Cancel any previous join
	const session = ++joinSession;
	currentRoomId = roomId;
	currentPeerId = peerId;
	consumedProducers = new Set();
	myProducerIds = [];
	expectedRemoteMeta = { audio: [], video: [] };
	hasJoinedRoom = false;
	error.set(null);

	try {
		const stream = preferredStream || (await getLocalMedia());
		if (session !== joinSession) return;
		localStream.set(stream);

		await api.createRoom(roomId).catch(() => {});
		if (session !== joinSession) return;

		const joinResult = await api.joinRoom(roomId, peerId, displayName);
		if (session !== joinSession) return;
		hasJoinedRoom = true;
		const existingProducers = joinResult.existingProducers || [];

		if (stream && stream.getAudioTracks().length > 0) {
			const audioResult = await api.produce(roomId, peerId, 'audio');
			if (session !== joinSession) return;
			myProducerIds.push(audioResult.producerId);
		}

		if (stream && stream.getVideoTracks().length > 0) {
			const videoResult = await api.produce(roomId, peerId, 'video');
			if (session !== joinSession) return;
			myProducerIds.push(videoResult.producerId);
		}

		for (const prodId of existingProducers) {
			if (!myProducerIds.includes(prodId)) {
				const consumeResult = await api.consume(roomId, peerId, prodId).catch((e) => {
					console.warn('Failed to consume producer', prodId, e);
					return null;
				});
				if (session !== joinSession) return;
				registerExpectedRemoteMeta(consumeResult);
				consumedProducers.add(prodId);
			}
		}

		pc = new RTCPeerConnection(RTC_CONFIG);

		pc.ontrack = (event) => {
			const streams = get(remoteStreams);
			const incoming = event.streams.length > 0 ? event.streams[0] : new MediaStream([event.track]);
			let entry = streams.get(incoming.id);
			if (!entry) {
				const meta = shiftExpectedRemoteMeta(event.track.kind);
				entry = {
					peerId: meta?.peerId || 'remote',
					displayName: meta?.displayName || 'Participant',
					kind: event.track.kind,
					stream: incoming,
					hasAudio: false,
					hasVideo: false
				};
				streams.set(incoming.id, entry);
			}
			entry.stream = incoming;
			entry.kind = event.track.kind;
			if (event.track.kind === 'audio') entry.hasAudio = true;
			if (event.track.kind === 'video') entry.hasVideo = true;
			remoteStreams.set(new Map(streams));
		};

		pc.oniceconnectionstatechange = () => {
			console.log('ICE state:', pc?.iceConnectionState);
		};

		if (stream) {
			for (const track of stream.getTracks()) {
				pc.addTrack(track, stream);
			}
		}

		const offer = await pc.createOffer();
		if (session !== joinSession) return;
		await pc.setLocalDescription(offer);

		const answer = await api.sendOffer(roomId, peerId, offer.sdp);
		if (session !== joinSession) return;
		await pc.setRemoteDescription({ type: 'answer', sdp: answer.sdp });

		joined.set(true);
		window.addEventListener('beforeunload', onBeforeUnload);
		startPolling(session);
	} catch (err) {
		if (session !== joinSession) return;
		console.error('Join failed:', err);
		error.set(err.message + ' [step: SDP/WebRTC negotiation]');
		// Don't leave — keep the error visible
	}
}

async function getLocalMedia() {
	try {
		return await navigator.mediaDevices.getUserMedia({ audio: true, video: true });
	} catch {}
	try {
		return await navigator.mediaDevices.getUserMedia({ audio: false, video: true });
	} catch {}
	try {
		return await navigator.mediaDevices.getUserMedia({ audio: true, video: false });
	} catch {}
	console.warn('No media devices found, joining as viewer');
	return null;
}

function onBeforeUnload() {
	if (hasJoinedRoom && currentRoomId && currentPeerId) {
		api.leaveSync(currentRoomId, currentPeerId);
	}
}

export async function leave() {
	joinSession++; // cancel any in-flight join
	stopPolling();
	window.removeEventListener('beforeunload', onBeforeUnload);

	if (pc) {
		pc.close();
		pc = null;
	}

	const stream = get(localStream);
	if (stream) {
		stream.getTracks().forEach((t) => t.stop());
		localStream.set(null);
	}

	remoteStreams.set(new Map());

	if (hasJoinedRoom && currentRoomId && currentPeerId) {
		await api.leaveRoom(currentRoomId, currentPeerId).catch(() => {});
	}

	joined.set(false);
	hasJoinedRoom = false;
	consumedProducers = new Set();
	myProducerIds = [];
	expectedRemoteMeta = { audio: [], video: [] };
}

/**
 * Synchronous cleanup for component teardown / page unload.
 */
export function cleanup() {
	joinSession++; // cancel any in-flight join
	stopPolling();
	window.removeEventListener('beforeunload', onBeforeUnload);

	if (pc) {
		pc.close();
		pc = null;
	}

	const stream = get(localStream);
	if (stream) {
		stream.getTracks().forEach((t) => t.stop());
		localStream.set(null);
	}

	remoteStreams.set(new Map());

	if (hasJoinedRoom && currentRoomId && currentPeerId) {
		api.leaveSync(currentRoomId, currentPeerId);
	}

	joined.set(false);
	hasJoinedRoom = false;
	consumedProducers = new Set();
	myProducerIds = [];
	expectedRemoteMeta = { audio: [], video: [] };
}

function startPolling(session) {
	stopPolling();
	pollTimer = setInterval(async () => {
		if (session !== joinSession) {
			stopPolling();
			return;
		}
		try {
			const result = await api.listProducers(currentRoomId);
			if (!result || session !== joinSession) return;

			const allProducers = result.producers || [];
			let newConsumers = false;

			for (const prodId of allProducers) {
				if (!consumedProducers.has(prodId) && !myProducerIds.includes(prodId)) {
					const consumeResult = await api.consume(currentRoomId, currentPeerId, prodId).catch((e) => {
						console.warn('Failed to consume producer', prodId, e);
						return null;
					});
					if (session !== joinSession) return;
					registerExpectedRemoteMeta(consumeResult);
					consumedProducers.add(prodId);
					newConsumers = true;
				}
			}

			if (newConsumers && pc && pc.signalingState !== 'closed') {
				const offer = await pc.createOffer();
				if (session !== joinSession) return;
				await pc.setLocalDescription(offer);
				const answer = await api.sendOffer(currentRoomId, currentPeerId, offer.sdp);
				if (session !== joinSession) return;
				await pc.setRemoteDescription({ type: 'answer', sdp: answer.sdp });
			}
		} catch (err) {
			if (session === joinSession) console.warn('Poll error:', err);
		}
	}, 3000);
}

function stopPolling() {
	if (pollTimer !== null) {
		clearInterval(pollTimer);
		pollTimer = null;
	}
}

function registerExpectedRemoteMeta(consumeResult) {
	if (!consumeResult) return;
	const kind = consumeResult.kind;
	if (kind !== 'audio' && kind !== 'video') return;
	expectedRemoteMeta[kind].push({
		peerId: consumeResult.sourcePeerId || 'remote',
		displayName: consumeResult.sourceDisplayName || 'Participant'
	});
}

function shiftExpectedRemoteMeta(kind) {
	if (kind !== 'audio' && kind !== 'video') return null;
	if (expectedRemoteMeta[kind].length === 0) return null;
	return expectedRemoteMeta[kind].shift() || null;
}

export function toggleMic() {
	const stream = get(localStream);
	if (!stream) return false;
	const audioTrack = stream.getAudioTracks()[0];
	if (audioTrack) {
		audioTrack.enabled = !audioTrack.enabled;
		return audioTrack.enabled;
	}
	return false;
}

export function toggleCamera() {
	const stream = get(localStream);
	if (!stream) return false;
	const videoTrack = stream.getVideoTracks()[0];
	if (videoTrack) {
		videoTrack.enabled = !videoTrack.enabled;
		return videoTrack.enabled;
	}
	return false;
}
