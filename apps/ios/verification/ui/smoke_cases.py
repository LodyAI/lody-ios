import sys
from pathlib import Path

BATCHES = {
    'pages': ['navigation', 'output-card', 'schedule-card', 'home-grouping-crash', 'home-status-drag', 'morph', 'sheet-zoom-project', 'directory-browser'],
    'send': ['create-keyboard', 'create-overview', 'create-composer-resize', 'send-scroll-normal', 'send-scroll-guide', 'send-scroll-queue'],
}
SUITES = {
    'core-home': ['navigation', 'home-grouping-crash'],
    'core-send': ['create-keyboard', 'send-scroll-normal'],
}
SUITES['core'] = SUITES['core-home'] + SUITES['core-send']
PHONE_CASES = [case for batch in BATCHES.values() for case in batch]
PAD_CASES = ['ipad-sidebar', 'ipad-create', 'ipad-chrome', 'ipad-today-pin', 'pad-layout']
CASES = PHONE_CASES + PAD_CASES
HOME_CASES = set(BATCHES['pages'] + PAD_CASES)
EXTRA_FLAGS = {
    'home-grouping-crash': ['--ui-verify-sticky-groups'],
    'home-status-drag': ['--ui-review-status'],
    'navigation': ['--ui-verify-session-tabs'],
    'schedule-card': ['--ui-verify-schedule-card'],
    'ipad-chrome': ['--ui-verify-mentions', '--ui-verify-throw'],
    **{case: ['--ui-verify-mentions'] for case in ('morph', 'sheet-zoom-project', 'ipad-create', 'ipad-sidebar')},
}


def case_command(case, udid, output):
    script, *mode = case.rsplit('-', 1) if case.startswith('send-scroll-') else [case]
    return [sys.executable, str(Path(__file__).with_name(script + '.py')), udid, str(output), *mode]
