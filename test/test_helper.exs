# SPDX-FileCopyrightText: 2026 James Harton
#
# SPDX-License-Identifier: Apache-2.0

# `:macos` tests need ffmpeg's AVFoundation input, which only exists there.
macos_only = if match?({:unix, :darwin}, :os.type()), do: [], else: [:macos]

# Every `assert_receive` here waits on another process - the sensor, its hub,
# the runtime - so the default 100 ms is a race under load, not an upper bound.
ExUnit.start(exclude: [:ffmpeg] ++ macos_only, assert_receive_timeout: 5_000)
