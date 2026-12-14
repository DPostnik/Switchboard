#!/usr/bin/env python3
"""Unit tests for test-target filter routing in scripts/swift-task.py."""
import importlib.util
from pathlib import Path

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


if __name__ == '__main__':
    test_targets_for_filters()
    print('swift-task filter routing tests passed.')
