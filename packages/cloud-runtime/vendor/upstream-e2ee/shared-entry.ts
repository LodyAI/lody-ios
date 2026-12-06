// Minimal browser-safe `@lody/shared` constants required by vendored E2EE modules.
export const SESSION_IMAGE_MAX_SIZE_BYTES = 5 * 1024 * 1024;
export const SESSION_IMAGE_ALLOWED_MIME_TYPES = [
  'image/png',
  'image/jpeg',
  'image/webp',
  'image/gif',
] as const;

export * from './packages/shared/src/encrypted-attachment.ts';
export * from './packages/shared/src/e2ee-device-signature.ts';
export * from './packages/shared/src/e2ee-execution-intent.ts';
export * from './packages/shared/src/e2ee-local-pairing.ts';
export * from './packages/shared/src/e2ee-remote-pairing.ts';
export * from './packages/shared/src/transient-gateway.ts';
export * from './packages/shared/src/workspace-streams-content.ts';
