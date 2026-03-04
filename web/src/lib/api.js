const BASE = '';

async function request(method, path, body) {
	const opts = {
		method,
		headers: { 'Content-Type': 'application/json' }
	};
	if (body !== undefined) {
		opts.body = JSON.stringify(body);
	}
	const res = await fetch(`${BASE}${path}`, opts);
	if (!res.ok) {
		const err = await res.json().catch(() => ({ error: res.statusText }));
		throw new Error(err.error || `HTTP ${res.status}`);
	}
	if (res.status === 204) return null;
	return res.json();
}

export function listRooms() {
	return request('GET', '/rooms');
}

export function createRoom(roomId) {
	return request('POST', '/rooms', { roomId });
}

export function getRoom(roomId) {
	return request('GET', `/rooms/${roomId}`);
}

export function joinRoom(roomId, peerId, displayName) {
	return request('POST', `/rooms/${roomId}/peers`, { peerId, displayName });
}

export function leaveRoom(roomId, peerId) {
	return request('DELETE', `/rooms/${roomId}/peers/${peerId}`);
}

export function updatePeer(roomId, peerId, patch) {
	return request('PATCH', `/rooms/${roomId}/peers/${peerId}`, patch);
}

export function produce(roomId, peerId, kind) {
	return request('POST', `/rooms/${roomId}/peers/${peerId}/produce`, { kind });
}

export function consume(roomId, peerId, producerId) {
	return request('POST', `/rooms/${roomId}/peers/${peerId}/consume`, { producerId });
}

export function sendOffer(roomId, peerId, sdp) {
	return request('POST', `/rooms/${roomId}/peers/${peerId}/sdp/offer`, { sdp });
}

export function getCapabilities(roomId) {
	return request('GET', `/rooms/${roomId}/capabilities`);
}

export function listProducers(roomId) {
	return request('GET', `/rooms/${roomId}/producers`);
}

export function listPeers(roomId) {
	return request('GET', `/rooms/${roomId}/peers`);
}

/** Fire-and-forget leave for page unload */
export function leaveSync(roomId, peerId) {
	fetch(`/rooms/${roomId}/peers/${peerId}`, {
		method: 'DELETE',
		keepalive: true
	}).catch(() => {});
}
