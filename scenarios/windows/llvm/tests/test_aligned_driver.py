# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

"""Exercise the shared recipe with a fake Ninja and no compiler, network or DUT."""
import csv
import importlib.util
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch


class AlignedDriverTests(unittest.TestCase):
    def setUp(self):
        path = Path(__file__).parents[4] / 'utilities' / 'open_source' / 'llvm_aligned' / 'driver.py'
        spec = importlib.util.spec_from_file_location('driver', path)
        self.driver = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.driver)
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.data = Path(temp.name)
        self.driver.BUILD = self.data / 'build'
        self.bin = self.driver.BUILD / 'bin'
        self.bin.mkdir(parents=True)

    def test_failed_clean_stops_before_timing_or_publication(self):
        with patch.object(subprocess, 'run', side_effect=subprocess.CalledProcessError(1, 'clean')) as run:
            with self.assertRaises(subprocess.CalledProcessError):
                self.driver.build(self.data, 'ninja', 16, 1)
        self.assertEqual(run.call_count, 1)
        self.assertTrue(run.call_args.kwargs['check'])
        self.assertFalse(list(self.data.glob('*.csv')))
        self.assertFalse(list(self.data.glob('*_build.log')))

    def test_successful_loops_keep_independent_logs_and_metrics(self):
        history = self.driver.BUILD / '.ninja_log'
        history.write_bytes(b'normal history')

        def ninja(command, **kwargs):
            self.assertNotIn('env', kwargs)
            if command[-2:] == ['-t', 'clean']:
                for file in self.bin.iterdir():
                    file.unlink()
            else:
                self.assertEqual(command[-2:], ['-j', '16'])
                for tool in ('clang', 'lld'):
                    (self.bin / (tool + ('.exe' if self.driver.WINDOWS else ''))).touch()
                kwargs['stdout'].write(b'build output')

        with patch.object(subprocess, 'run', side_effect=ninja), \
             patch.object(self.driver, 'output', return_value='clang version 21.1.8'), \
             patch.object(self.driver.time, 'perf_counter', side_effect=[1, 4, 5, 7]):
            for index in (1, 2):
                self.driver.build(self.data, 'ninja', 16, index)
        self.assertEqual([p.read_bytes() for p in self.data.glob('*_build.log')], [b'build output'] * 2)
        with next(self.data.glob('*_loops.csv')).open() as stream:
            rows = list(csv.DictReader(stream))
        self.assertEqual([(r['loop'], float(r['build_time'])) for r in rows], [('1', 3), ('2', 2)])
        self.assertEqual(history.read_bytes(), b'normal history')
        self.assertFalse(list(self.data.glob('*profile*')))

    def test_profiles_are_single_invocation_and_never_time_or_publish(self):
        directory = self.data / 'build-profile'
        (directory / 'bin').mkdir(parents=True)
        history = directory / '.ninja_log'
        history.write_bytes(b'prior build')
        clean_history = self.driver.BUILD / '.ninja_log'
        clean_history.write_bytes(b'untouched')
        sample = b'# ninja log v7\n0\t4\t0\tbin/clang\t1234\n'

        def ninja(command, **kwargs):
            self.assertEqual(command[2], directory)
            if command[-1] == 'clean':
                for file in (directory / 'bin').iterdir():
                    file.unlink()
                return
            self.assertFalse(history.exists())
            history.write_bytes(sample)
            for tool in ('clang', 'lld'):
                (directory / 'bin' / (tool + ('.exe' if windows else ''))).touch()
            if windows:
                self.assertIn('/time', kwargs['env']['LINK'])
                self.assertEqual(kwargs['env']['VERBOSE'], '1')
                kwargs['stdout'].write(b'Total Linking Time:   4 ms (100.0%)\n')
            else:
                self.assertNotIn('LINK', kwargs['env'])
                self.assertNotIn('VERBOSE', kwargs['env'])

        with patch.dict(self.driver.os.environ, {}, clear=True), \
             patch.object(subprocess, 'run', side_effect=ninja), \
             patch.object(self.driver, 'output', return_value='clang version 21.1.8'), \
             patch.object(self.driver.time, 'perf_counter', side_effect=AssertionError('profile was timed')):
            for index, windows in enumerate((True, False), 1):
                self.driver.WINDOWS = windows
                self.driver.build(self.data, 'ninja', 16, index, profile=True)
                self.assertNotIn('LINK', self.driver.os.environ)
                self.assertNotIn('VERBOSE', self.driver.os.environ)
        self.assertEqual(clean_history.read_bytes(), b'untouched')
        self.assertEqual([p.read_bytes() for p in self.data.glob('*.ninja_log')], [sample, sample])
        self.assertFalse(list(self.data.glob('*.csv')))

    def test_missing_windows_link_timers_fail_closed(self):
        self.driver.WINDOWS = True
        directory = self.data / 'build-profile'
        (directory / 'bin').mkdir(parents=True)

        def ninja(command, **kwargs):
            if command[-1] != 'clean':
                (directory / '.ninja_log').write_bytes(b'# ninja log v7\n0\t4\t0\tbin/clang.exe\t1234\n')
                for name in ('clang.exe', 'lld.exe'):
                    (directory / 'bin' / name).touch()

        with patch.object(subprocess, 'run', side_effect=ninja), \
             patch.object(self.driver, 'output', return_value='clang version 21.1.8'):
            with self.assertRaisesRegex(RuntimeError, 'lld-link /time'):
                self.driver.build(self.data, 'ninja', 16, 1, profile=True)
        self.assertFalse(list(self.data.glob('*.csv')))
