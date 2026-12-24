# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root for full license information.

from scenarios.common._orchardcore import controller


class MacOrchardCore(controller.MatchedBuild):
    """Build the same pinned OrchardCore solution natively on Apple Silicon."""

    module = "mac_orchardcore"
    rid = "osx-arm64"
    controller.defaults(module, rid)
