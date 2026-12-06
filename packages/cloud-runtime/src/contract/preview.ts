import { z } from 'zod/v4';

const str = z.string();
const id = str.min(1);
const opt = str.optional();
const num = z.number();
const intOpt = num.int().optional();
const boolOpt = z.boolean().optional();
const rect = { x: num, y: num, width: num, height: num };
const base = { workspaceId: id, sessionId: id, userId: str };
const commonCmds = [
  z.object({ action: z.literal('list') }),
  z.object({ action: z.literal('status'), operationId: id.optional() }),
  z.object({
    action: z.literal('stop'),
    operationId: id,
    shutdownDevice: boolOpt,
  }),
] as const;
const devTail = {
  name: str,
  runtime: str,
  deviceType: str,
  state: str,
  available: z.boolean(),
  unavailableReason: opt,
  occupancy: z.enum(['available', 'this-session', 'other-session']),
};
const previewTail = {
  phase: z.enum([
    'preparing',
    'booting',
    'connecting',
    'ready',
    'closed',
    'failed',
  ]),
  transport: z.enum(['local', 'remote']),
  viewerUrl: id.optional(),
  message: opt,
};
const exterior = z.object({
  geometry: z.object({
    width: num,
    height: num,
    screen: z.object({ ...rect, radius: num }),
    buttons: z.array(
      z.object({
        ...rect,
        button: z.enum(['home', 'lock', 'volume-up', 'volume-down', 'action']),
      }),
    ),
  }),
  pngBase64: str,
});

const deviceResult = <K extends 'udid' | 'id'>(key: K, withExterior = false) =>
  z.object({
    type: opt,
    sessionId: opt,
    success: boolOpt,
    devices: z
      .array(
        z.object({ [key]: id, ...devTail } as {
          [P in K]: typeof id;
        } & typeof devTail),
      )
      .optional(),
    ...(withExterior ? { exterior: exterior.optional() } : {}),
    preview: z
      .object({ operationId: id, [key]: id, ...previewTail } as {
        operationId: typeof id;
      } & { [P in K]: typeof id } & typeof previewTail)
      .optional(),
    error: opt,
    status: intOpt,
    message: opt,
    capabilities: z.record(str, num.int()).optional(),
  });

export const SessionPreviewParams = z
  .object({
    sessionId: id,
    userId: str,
    action: z.enum(['create', 'status', 'revoke']).optional(),
    restart: boolOpt,
    stopProcess: boolOpt,
  })
  .meta({ id: 'SessionPreviewParams' });

export const SessionPreviewResult = z
  .object({
    url: id.optional(),
    expiresAt: num.optional(),
    active: boolOpt,
    error: opt,
    message: opt,
    status: intOpt,
  })
  .meta({ id: 'SessionPreviewResult' });

export const IosSimulatorControlParams = z
  .object({
    ...base,
    command: z.discriminatedUnion('action', [
      commonCmds[0],
      z.object({ action: z.literal('exterior'), udid: id }),
      z.object({ action: z.literal('start'), udid: id }),
      commonCmds[1],
      commonCmds[2],
    ]),
  })
  .meta({ id: 'IosSimulatorControlParams' });

export const IosSimulatorControlResult = deviceResult('udid', true).meta({
  id: 'IosSimulatorControlResult',
});

/** Android preview: exact AVD names (`id`), no bezel artwork, optional quality preset. */
export const AndroidEmulatorControlParams = z
  .object({
    ...base,
    command: z.discriminatedUnion('action', [
      commonCmds[0],
      z.object({
        action: z.literal('start'),
        id: str.regex(/^[a-zA-Z0-9_.-]{1,200}$/),
        quality: z.enum(['saver', 'balanced', 'clear']).optional(),
      }),
      commonCmds[1],
      commonCmds[2],
    ]),
  })
  .meta({ id: 'AndroidEmulatorControlParams' });

export const AndroidEmulatorControlResult = deviceResult('id').meta({
  id: 'AndroidEmulatorControlResult',
});
