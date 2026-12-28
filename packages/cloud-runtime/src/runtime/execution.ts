export type SteerReceipt = {
  targetId: string;
  state: 'confirming' | 'accepted' | 'unknown' | 'waiting' | 'rejected';
};

/** Display-only evidence. Never writes inferred relationships into shared history. */
export function executionProjection(
  raw: any[],
  live: boolean,
  receipts: ReadonlyMap<string, SteerReceipt> = new Map(),
  hasSegmentBlocker?: (entry: any) => boolean,
) {
  const result = new Map<
    string,
    {
      executionId?: string;
      executionFinished?: boolean;
      steerCount?: number;
      delivery?: SteerReceipt['state'];
      holdOpen?: boolean;
    }
  >();
  const users = new Map(
    raw.filter((e) => e.role === 'user').map((e) => [e.id, e]),
  );
  const assistants = raw.filter((e) => e.role === 'assistant');
  const lastAssistant = assistants.at(-1);
  const hasActiveAssistant =
    !!lastAssistant &&
    lastAssistant.finished !== true &&
    typeof lastAssistant.endedAt !== 'number';
  for (const entry of users.values()) {
    const receipt = receipts.get(entry.id);
    const intent =
      entry.status === 'pending_apply' ||
      entry.status === 'delivery_unknown' ||
      entry.inputConfig?._lodyDeliveryKind === 'steer';
    const targetId = receipt?.targetId ?? entry.inputConfig?._lodySteerTarget;
    if (receipt || intent) {
      let delivery: SteerReceipt['state'] | undefined =
        receipt?.state ?? 'confirming';
      if (entry.status === 'delivery_unknown') delivery = 'unknown';
      else if (['canceled', 'failed'].includes(entry.status))
        delivery = undefined;
      else if (
        ['processing', 'handled'].includes(entry.status) ||
        assistants.some((e) => e.userTurnId === entry.id)
      )
        delivery = 'accepted';
      else if (
        ['pending', 'seen'].includes(entry.status) &&
        receipt?.state !== 'accepted'
      )
        delivery = 'waiting';
      // A running assistant is not evidence that this client still has a
      // request in flight after a restart.
      else if (entry.status === 'pending_apply' && !receipt)
        delivery = 'unknown';
      if (delivery) result.set(entry.id, { delivery });
      if (
        targetId &&
        entry.status !== 'delivery_unknown' &&
        delivery &&
        (delivery === 'accepted' ||
          (hasActiveAssistant &&
            ['confirming', 'unknown'].includes(delivery))) &&
        !raw.some((e) => e.role === 'assistant' && e.userTurnId === entry.id)
      ) {
        result.set(targetId, { ...result.get(targetId), holdOpen: true });
      }
    }
  }
  const providers = new Map<string, any[]>();
  for (const entry of raw) {
    if (
      entry.role !== 'assistant' ||
      typeof entry.acpTurnId !== 'string' ||
      !entry.acpTurnId ||
      !users.has(entry.userTurnId)
    )
      continue;
    const group = providers.get(entry.acpTurnId) ?? [];
    group.push(entry);
    providers.set(entry.acpTurnId, group);
  }
  for (const segments of providers.values()) {
    if (segments.length < 2) continue;
    // Equality of the provider turn plus delivered steer provenance proves a
    // continuation. Adjacency, timestamps, or a pre-written marker alone do not.
    const root = segments[0].userTurnId;
    const guides = segments.slice(1).map((e) => users.get(e.userTurnId));
    if (
      !guides.every(
        (u) =>
          u.inputConfig?._lodyDeliveryKind === 'steer' &&
          ['processing', 'handled'].includes(u.status),
      )
    )
      continue;
    if (new Set(segments.map((e) => e.userTurnId)).size !== segments.length)
      continue;
    const last = segments.at(-1)!;
    const finished =
      live &&
      segments.every(
        (e) => e.finished === true && !result.get(e.id)?.holdOpen,
      ) &&
      users.get(last.userTurnId)?.status === 'handled' &&
      !segments.some((e) => {
        if (hasSegmentBlocker) return hasSegmentBlocker(e);
        return (e.items ?? []).some(
          (i: any) =>
            i.name === 'chat_failed' || i.permissionRequest?.outcome === null,
        );
      });
    for (const entry of segments) {
      for (const id of [entry.id, entry.userTurnId]) {
        result.set(id, {
          ...result.get(id),
          executionId: root,
          executionFinished: finished,
          steerCount: guides.length,
        });
      }
    }
  }
  return result;
}
