// Copyright (c) Microsoft. All rights reserved.
// Licensed under the MIT license. See LICENSE file in the project root for full license information.

// npm's offline switch does not cover JS build scripts. Keep IPC (pipes/Unix
// sockets) working, but fail the iteration even if a script catches the error.
const fs = require('node:fs');
const net = require('node:net');
const log = message => fs.appendFileSync(process.env.HOBL_NETWORK_LOG, `${message}\n`);
log(`node ${process.pid} ${process.arch} ${process.version} ${process.argv[1]}`);
const connect = net.Socket.prototype.connect;
net.Socket.prototype.connect = function (...args) {
    const options = Array.isArray(args[0]) ? args[0][0] : args[0];
    if (options?.path || (typeof options === 'string' && !/^\d+$/.test(options))) {
        return connect.apply(this, args);
    }
    log(`blocked TCP ${process.pid}`);
    throw new Error('Network access during VS Code compilation');
};
