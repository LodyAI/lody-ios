import { ScheduleTriggerSchema, type ScheduleTrigger } from './packages/shared/src/schedule-types.ts';

export function validateScheduleTrigger(value: unknown): ScheduleTrigger {
  const trigger = ScheduleTriggerSchema.parse(value);
  if (trigger.kind === 'cron') {
    const fields = trigger.expression.trim().split(/\s+/);
    if (
      fields.length !== 5 ||
      fields.some((field) => !/^[\d*,/\-A-Za-z]+$/.test(field)) ||
      /[LW?#@+]/i.test(
        trigger.expression.replace(
          /(?:JAN|FEB|MAR|APR|MAY|JUN|JUL|AUG|SEP|OCT|NOV|DEC|SUN|MON|TUE|WED|THU|FRI|SAT)/gi,
          '',
        ),
      )
    ) {
      throw new Error('Schedule cron must use standard five-field syntax');
    }
    new Intl.DateTimeFormat('en', { timeZone: trigger.timeZone }).format(0);
  }
  return trigger;
}
