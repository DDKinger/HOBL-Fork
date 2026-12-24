# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

from scenarios.common._orchardcore import controller


class OrchardCore(controller.MatchedBuild):
    """Build a pinned OrchardCore solution on Windows Arm64 with a private .NET SDK."""

    module = "orchardcore"
    rid = "win-arm64"
    controller.defaults(module, rid)
