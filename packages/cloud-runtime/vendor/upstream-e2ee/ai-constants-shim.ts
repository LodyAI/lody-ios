// Pure browser-safe constants from `@lody/shared/src/ai` for `encrypted-attachment.ts`.
export const SESSION_IMAGE_MAX_SIZE_BYTES = 5 * 1024 * 1024;
export const SESSION_IMAGE_ALLOWED_MIME_TYPES = [
  'image/png',
  'image/jpeg',
  'image/webp',
  'image/gif',
] as const;
