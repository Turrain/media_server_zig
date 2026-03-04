import { writable } from 'svelte/store';

/** @type {import('svelte/store').Writable<string|null>} */
export const roomId = writable(null);

/** @type {import('svelte/store').Writable<string|null>} */
export const peerId = writable(null);

/** @type {import('svelte/store').Writable<MediaStream|null>} */
export const localStream = writable(null);

/** @type {import('svelte/store').Writable<Map<number, {peerId: string, kind: string, stream: MediaStream}>>} */
export const remoteStreams = writable(new Map());

/** @type {import('svelte/store').Writable<boolean>} */
export const micEnabled = writable(true);

/** @type {import('svelte/store').Writable<boolean>} */
export const camEnabled = writable(true);

/** @type {import('svelte/store').Writable<boolean>} */
export const joined = writable(false);

/** @type {import('svelte/store').Writable<string|null>} */
export const error = writable(null);
