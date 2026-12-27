// Keep temporary binary strings small on older WebKit. Every non-final
// piece must end on a Base64 quantum (three bytes or four characters).
const BASE64_CHUNK_SIZE = 3 * 4096;

type Uint8ArrayWithBase64 = Uint8Array & { toBase64?: () => string };
type Uint8ArrayConstructorWithBase64 = Uint8ArrayConstructor & {
  fromBase64?: (encoded: string) => Uint8Array;
};

export function bytesToBase64(bytes: Uint8Array): string {
  if (bytes.byteLength === 0) return '';
  const nativeToBase64 = (bytes as Uint8ArrayWithBase64).toBase64;
  if (typeof nativeToBase64 === 'function') {
    return nativeToBase64.call(bytes);
  }
  const parts: string[] = [];
  for (let offset = 0; offset < bytes.byteLength; offset += BASE64_CHUNK_SIZE) {
    const end = Math.min(offset + BASE64_CHUNK_SIZE, bytes.byteLength);
    parts.push(
      btoa(
        String.fromCharCode.apply(
          null,
          bytes.subarray(offset, end) as unknown as number[],
        ),
      ),
    );
  }
  return parts.join('');
}

export function base64ToBytes(encoded: string): Uint8Array {
  if (!encoded) return new Uint8Array(0);
  const nativeFromBase64 = (Uint8Array as Uint8ArrayConstructorWithBase64)
    .fromBase64;
  if (typeof nativeFromBase64 === 'function') {
    return nativeFromBase64.call(Uint8Array, encoded);
  }
  // Old WebKit has no Uint8Array.fromBase64. Keep the temporary binary
  // string bounded even for a snapshot spanning many native calls.
  const padding = encoded.endsWith('==') ? 2 : Number(encoded.endsWith('='));
  const out = new Uint8Array(Math.floor((encoded.length * 3) / 4) - padding);
  let at = 0;
  for (let start = 0; start < encoded.length; start += 65536) {
    const binary = atob(encoded.slice(start, start + 65536));
    for (let i = 0; i < binary.length; i += 1) out[at++] = binary.charCodeAt(i);
  }
  return out;
}
