# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

"""Shared host-side options and staging for the two Node.js scenarios."""

import re
from core.parameters import Params


def register(module):
    Params.setDefault(module, 'aligned', '0', desc="Build only the native Release node target.", valOptions=['0', '1'])
    Params.setDefault(module, 'jobs', '8', desc="Parallel work budget for aligned builds (1-64).")
    Params.setDefault(module, 'profile', '0', desc="Instrument the aligned build only; not a timing run.", valOptions=['0', '1'])
    if module == 'nodejs':
        Params.setDefault(module, 'workload_drive', '', desc="Optional local drive letter (e.g. D:) for aligned builds.")
        Params.setDefault(module, 'defender_exclusion', '0', desc="Reversible Defender path exclusion during aligned build.", valOptions=['0', '1'])


def stage(scenario, platform, extension):
    module = scenario.module
    aligned = Params.get(module, 'aligned')
    profile = Params.get(module, 'profile')
    jobs = Params.get(module, 'jobs')
    drive = Params.get(module, 'workload_drive').strip() if module == 'nodejs' else ''
    de = Params.get(module, 'defender_exclusion').strip() if module == 'nodejs' else '0'
    if aligned not in ('0', '1') or profile not in ('0', '1') or de not in ('0', '1'):
        raise ValueError("aligned, profile, and defender_exclusion must be 0 or 1")
    if drive and not re.fullmatch(r"[A-Za-z]:", drive):
        raise ValueError("workload_drive must be a drive letter such as C: or D:")
    if not jobs.isascii() or not jobs.isdecimal() or not 1 <= int(jobs) <= 64:
        raise ValueError("jobs must be an integer between 1 and 64")
    if aligned == '0' and (profile == '1' or jobs != '8' or drive or de == '1'):
        raise ValueError("profile, jobs, workload_drive, and defender_exclusion require aligned=1")
    scenario.aligned = aligned == '1'
    scenario.jobs = int(jobs)
    scenario.profile = profile == '1'
    scenario.workload_drive = drive.upper()
    scenario.defender_exclusion = de == '1'
    if scenario.aligned and int(scenario.loops) < 1:
        raise ValueError("aligned builds require at least one loop")
    if scenario.aligned:
        scenario.target += "_aligned"

    # Directory uploads delete the destination. Refresh files even when an older
    # branch's timestamps are newer, without removing prep-installed resources.
    scenario._remote_make_dir(scenario.target)
    source = f"scenarios\\{platform}\\{module}\\{scenario.resources}"
    for phase in ('prep', 'run', 'teardown'):
        scenario._upload(f"{source}\\{module}_{phase}.{extension}", scenario.target, check_modified=False)
    if scenario.aligned:
        scenario._upload(r"utilities\open_source\nodejs_build.py", scenario.target, check_modified=False)

    drive_tag = f"_drv_{scenario.workload_drive[0]}" if scenario.workload_drive else ''
    suffix = scenario.prep_version + (f'_aligned1{drive_tag}' if scenario.aligned else '')
    if not scenario.checkPrepStatus([module + suffix]):
        return
    try:
        if not scenario.aligned or scenario.checkPrepStatus([module + scenario.prep_version]):
            if platform == 'windows':
                for arch in ('arm64', 'x64'):
                    scenario._upload(f"{source}\\.vsconfig_{arch}", scenario.target, check_modified=False)
            scenario.prepare_tools()
        if scenario.aligned:
            scenario.run_aligned('prepare')
    finally:
        scenario._copy_data_from_remote(scenario.result_dir)
    scenario.createPrepStatusControlFile(suffix)
