#!/usr/bin/env python3
"""Unit tests for test selection in scripts/swift-task.py."""
import contextlib
import importlib.util
import io
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location('swift_task', ROOT / 'scripts/swift-task.py')
swift_task = importlib.util.module_from_spec(spec)
spec.loader.exec_module(swift_task)


def test_targets_for_filters():
    both = ('ContextCoreTests', 'ContextDeskTests')
    assert swift_task.targets_for_filters([]) == both
    assert swift_task.targets_for_filters(['QueueTests']) == ('ContextDeskTests',)
    assert swift_task.targets_for_filters(['AgentCommandPolicyTests']) == ('ContextCoreTests',)
    assert swift_task.targets_for_filters(['QueueTests', 'AgentCommandPolicyTests']) == both
    assert swift_task.targets_for_filters(['ContextCoreTests.someTest']) == ('ContextCoreTests',)
    assert swift_task.targets_for_filters(['ContextDeskTests.someTest']) == ('ContextDeskTests',)
    assert swift_task.targets_for_filters([r'(?:^|[/.])(?:AgentCommandPolicyTests|ExternalSandboxTests)\.swift:']) == ('ContextCoreTests',)
    assert swift_task.targets_for_filters([r'(?:^|[/.])(?:QueueTests|MobileInteractionTests)\.swift:']) == ('ContextDeskTests',)
    assert swift_task.targets_for_filters([r'(?:^|[/.])(?:QueueTests|AgentCommandPolicyTests)\.swift:']) == both
    # Bare function names, @Suite names, and unknown regexes must safely fall back to all targets.
    assert swift_task.targets_for_filters(['chatControlsDoNotPushTextOutsideNarrowDetail']) == both
    assert swift_task.targets_for_filters(['UnknownFileTests']) == both
    assert swift_task.targets_for_filters([r'[./](?:someFailedTest)\(']) == both

    assert swift_task.targets_for_filters([r'^ContextCoreTests\.a\(', r'^ContextCoreTests\.Suite/']) == ('ContextCoreTests',)
    assert swift_task.targets_for_filters([r'^ContextCoreTests\.a\(', r'^ContextDeskTests\.b\(']) == both


CORE_FIXTURE = """
// @Test(.tags(.critical)) func commentedOut() {}
@Test func plain() { let text = "@Test(.tags(.critical)) func inString() {}" }
@Test(.tags(.critical)) func topLevel() {}
@Test(
    "Name with ) and .tags(.quarantine)", // note )
    .enabled(if: check(1)),
    .tags(.quarantine, .critical),
    arguments: [("a", 1), ("(", 2)]
) @MainActor
func multiLine(_ value: (String, Int)) async throws {}
@Test(.tags(.criticalPath)) func otherTag() {}
"""
DESK_FIXTURE = """
@MainActor @Suite(.serialized, .tags(.critical)) final class WholeSuite {
    @Test func member() {}
}
@Suite struct Mixed {
    @Test(.tags(.critical)) @MainActor func inside() {}
    @Test func outside() {}
}
extension Mixed {
    struct Nested {
        @Test(.tags(Tag.critical), arguments: [1]) func deep(value: Int) {}
    }
}
@MainActor @Test(.tags(.critical)) func afterSuite() {}
"""


def test_tagged_test_patterns():
    with tempfile.TemporaryDirectory() as root:
        for target, source in [('ContextCoreTests', CORE_FIXTURE), ('ContextDeskTests', DESK_FIXTURE)]:
            (Path(root) / target).mkdir()
            (Path(root) / target / 'Fixture.swift').write_text(source)
        critical = swift_task.tagged_test_patterns('critical', root)
        assert critical == [
            r'^ContextCoreTests\.topLevel\(', r'^ContextCoreTests\.multiLine\(', r'^ContextDeskTests\.WholeSuite/',
            r'^ContextDeskTests\.Mixed/(?:\w+/)*inside\(', r'^ContextDeskTests\.Mixed/(?:\w+/)*deep\(', r'^ContextDeskTests\.afterSuite\(',
        ], critical
        assert swift_task.tagged_test_patterns('quarantine', root) == [r'^ContextCoreTests\.multiLine\(']
        matches = lambda test_id: any(re.search(pattern, test_id) for pattern in critical)
        assert matches('ContextDeskTests.Mixed/Nested/deep(value:)/Fixture.swift:12:9')
        assert not matches('ContextDeskTests.Mixed/outside()/Fixture.swift:7:5')
        assert not matches('ContextCoreTests.topLevelOther()/Fixture.swift:4:1')
        # A tagged test that cannot be resolved must fail loudly, never drop out of the selection.
        (Path(root) / 'ContextCoreTests/Fixture.swift').write_text('@Test(.tags(.critical)) func `raw name`() {}\n')
        try:
            swift_task.tagged_test_patterns('critical', root)
        except RuntimeError:
            pass
        else:
            raise AssertionError('an unreadable tagged test was ignored')


def test_run_tests_passes_skips_to_the_run_and_its_retry():
    commands = []

    def execute(command):
        commands.append(command)
        if len(commands) == 1:
            error = subprocess.CalledProcessError(1, command)
            error.failed_tests = {'flaky'}
            raise error

    with contextlib.redirect_stdout(io.StringIO()):
        swift_task.run_tests(execute, ['run'], ['A'], skips=['Q'])
    assert commands[0] == ['run', '--filter', 'A', '--skip', 'Q']
    assert commands[1][-2:] == ['--skip', 'Q'] and '--no-parallel' in commands[1]


if __name__ == '__main__':
    test_targets_for_filters()
    test_tagged_test_patterns()
    test_run_tests_passes_skips_to_the_run_and_its_retry()
    print('swift-task selection tests passed.')
