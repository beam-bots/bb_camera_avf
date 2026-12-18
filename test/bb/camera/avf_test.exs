# SPDX-FileCopyrightText: 2026 James Harton
#
# SPDX-License-Identifier: Apache-2.0

defmodule BB.Camera.AVFTest do
  @moduledoc false
  # The stub reports to a registered name, which is global.
  use ExUnit.Case, async: false

  alias BB.Camera.AVF
  alias BB.Camera.AVF.Test.StubBot
  alias BB.Camera.FFmpeg.Test.StubBackend
  alias BB.Camera.{Format, Media}
  alias BB.Error.Invalid.Camera.{UnknownStreamInfo, UnsupportedFormat}
  alias BB.Message
  alias BB.Message.Camera.{BeginCapture, EndCapture}

  @topic [:sensor, :head, :eye]
  @i420 {:raw, :I420}

  setup do
    Process.register(self(), :bb_camera_avf_stub_observer)
    start_supervised!(StubBot)

    :ok
  end

  describe "discovery" do
    test "finds the camera on a running robot" do
      assert [camera] = BB.Camera.discover(StubBot)
      assert camera.name == :eye
      assert camera.path == [:head, :eye]
      assert camera.module == BB.Camera.AVF
      assert camera.stream_info.format == @i420
      assert {camera.stream_info.width, camera.stream_info.height} == {640, 480}
    end

    test "reports no device name, url or credential through discovery" do
      [camera] = BB.Camera.discover(StubBot)

      refute camera |> Map.from_struct() |> Map.has_key?(:options)
      refute camera |> inspect(limit: :infinity) |> String.contains?("Stub Camera")
    end
  end

  describe "stream_info/1" do
    test "is pure, and answers for a robot that was never started" do
      assert {:ok, info} =
               AVF.stream_info(device: "Not Plugged In", width: 320, height: 200)

      assert {info.width, info.height} == {320, 200}
      assert info.format == @i420
    end

    test "refuses dimensions I420 cannot take" do
      assert {:error, %UnsupportedFormat{reason: :invalid_dimensions}} =
               AVF.stream_info(device: "Stub Camera", width: 321, height: 240)

      assert {:error, %UnsupportedFormat{reason: :invalid_dimensions}} =
               AVF.stream_info(device: "Stub Camera", width: 320, height: 241)
    end

    test "refuses to guess when an option is an unresolved parameter reference" do
      assert {:error, %UnknownStreamInfo{}} =
               AVF.stream_info(device: "Stub Camera", width: {:param, [:camera, :w]})
    end
  end

  describe "one capture, many consumers" do
    test "two consumers share a single capture" do
      {:ok, first} = Media.open(StubBot, :eye, format: @i420)
      assert_receive {:stub_opened, stub, _command}

      {:ok, second} = Media.open(StubBot, :eye, format: @i420)

      # A second ffmpeg would have announced itself here.
      refute_received {:stub_opened, _other, _command}

      image = raw_frame(640, 480)
      :ok = StubBackend.feed(stub, image)

      assert {:ok, %Message{payload: frame_one}} = Media.next(first, 5_000)
      assert {:ok, %Message{payload: frame_two}} = Media.next(second, 5_000)
      assert frame_one.data == image
      assert frame_two.data == image

      Media.close(first)
      Media.close(second)
    end

    test "no second capture is opened until the first has really gone" do
      {:ok, session} = Media.open(StubBot, :eye, format: @i420)
      assert_receive {:stub_opened, stub, _command}

      :ok = Media.close(session)
      assert_receive {:stub_stop_requested, ^stub}

      # The stub has been asked to stop but has not exited, so as far as this
      # driver knows ffmpeg still holds the device.
      {:ok, _session} = Media.open(StubBot, :eye, format: @i420)

      # A synchronous round trip through the hub proves the request has been
      # handled, so an empty mailbox means no second capture was opened.
      BB.Camera.stream_info(StubBot, :eye)
      refute_received {:stub_opened, _other, _command}

      # Once the old one is really gone, the new one starts.
      :ok = StubBackend.exited(stub, 0)
      assert_receive {:stub_opened, second, _command}
      refute second == stub
    end

    test "capture stops when the last consumer leaves, and starts again for the next" do
      {:ok, session} = Media.open(StubBot, :eye, format: @i420)
      assert_receive {:stub_opened, stub, _command}

      :ok = Media.close(session)
      assert_receive {:stub_stop_requested, ^stub}
      :ok = StubBackend.exited(stub, 0)

      {:ok, session} = Media.open(StubBot, :eye, format: @i420)
      assert_receive {:stub_opened, _stub, _command}

      Media.close(session)
    end
  end

  describe "lifecycle on pubsub" do
    test "publishes capture start and end, and never a frame" do
      BB.subscribe(StubBot, @topic)

      {:ok, session} = Media.open(StubBot, :eye, format: @i420)
      assert_receive {:stub_opened, stub, _command}

      # Nothing has been captured yet, so nothing claims it has been.
      BB.Camera.stream_info(StubBot, :eye)
      refute_received {:bb, @topic, %BB.Message{payload: %BeginCapture{}}}

      :ok = StubBackend.feed(stub, raw_frame(640, 480))

      assert_receive {:bb, @topic, %BB.Message{payload: %BeginCapture{} = begun}}
      assert begun.stream_info.format == @i420

      assert {:ok, _frame} = Media.next(session, 5_000)

      :ok = Media.close(session)
      assert_receive {:stub_stop_requested, ^stub}
      :ok = StubBackend.exited(stub, 0)

      assert_receive {:bb, @topic, %BB.Message{payload: %EndCapture{} = ended}}
      assert ended.reason in [:no_subscribers, :driver_stopped]

      refute_received {:bb, @topic, %BB.Message{payload: %{data: _data}}}
    end

    test "a capture that never produces a frame is a failure, not a beginning" do
      BB.subscribe(StubBot, @topic)

      {:ok, _session} = Media.open(StubBot, :eye, format: @i420)
      assert_receive {:stub_opened, stub, _command}

      # ffmpeg exits non-zero without ever writing an image, which is what a
      # missing or busy device looks like.
      :ok = StubBackend.exited(stub, 1)

      assert_receive {:bb, @topic, %BB.Message{payload: %EndCapture{} = ended}}
      assert ended.reason == :error
      assert ended.error

      refute_received {:bb, @topic, %BB.Message{payload: %BeginCapture{}}}
    end
  end

  describe "the frames it delivers" do
    test "carry the forced format and size, and the bytes exactly as read" do
      {:ok, session} = Media.open(StubBot, :eye, format: @i420)
      assert_receive {:stub_opened, stub, _command}

      image = raw_frame(640, 480)
      :ok = StubBackend.feed(stub, image)

      assert {:ok, %Message{frame_id: :eye, payload: frame}} = Media.next(session, 5_000)
      assert frame.format == @i420
      assert {frame.width, frame.height} == {640, 480}
      assert frame.data == image

      Media.close(session)
    end

    test "are cut from the stream by size, however the reads fall" do
      {:ok, session} = Media.open(StubBot, :eye, format: @i420)
      assert_receive {:stub_opened, stub, _command}

      image = raw_frame(640, 480)
      {head, tail} = :erlang.split_binary(image, 4096)
      :ok = StubBackend.feed(stub, head)
      :ok = StubBackend.feed(stub, tail)

      assert {:ok, %Message{payload: frame}} = Media.next(session, 5_000)
      assert frame.data == image

      Media.close(session)
    end
  end

  describe "reconfiguring from a parameter" do
    test "a new width restarts capture with it" do
      BB.subscribe(StubBot, @topic)

      {:ok, session} = Media.open(StubBot, :eye, format: @i420)
      assert_receive {:stub_opened, stub, _command}
      :ok = StubBackend.feed(stub, raw_frame(640, 480))
      assert {:ok, _frame} = Media.next(session, 5_000)
      assert_receive {:bb, @topic, %BB.Message{payload: %BeginCapture{}}}

      :ok = BB.Parameter.set(StubBot, [:camera, :width], 320)

      # The running capture has to be gone before a replacement is opened.
      assert_receive {:stub_stop_requested, ^stub}
      refute_received {:stub_opened, _other, _command}
      :ok = StubBackend.exited(stub, 0)

      assert_receive {:bb, @topic, %BB.Message{payload: %EndCapture{reason: :driver_stopped}}}
      assert_receive {:stub_opened, restarted, {_executable, args, _opts}}
      assert "320x480" in args

      # And the replacement only claims to be capturing once it really is.
      :ok = StubBackend.feed(restarted, raw_frame(320, 480))
      assert_receive {:bb, @topic, %BB.Message{payload: %BeginCapture{} = begun}}
      assert {begun.stream_info.width, begun.stream_info.height} == {320, 480}
    end

    test "a value the parameter's own type refuses never reaches the driver" do
      assert {:error, _reason} = BB.Parameter.set(StubBot, [:camera, :width], "wide")
    end

    test "a width I420 cannot take is refused, and capture carries on at the old one" do
      BB.subscribe(StubBot, [:param_rejected, :camera, :width])
      BB.subscribe(StubBot, [:param, :camera, :width])
      sensor = BB.Process.whereis(StubBot, :eye)

      {:ok, session} = Media.open(StubBot, :eye, format: @i420)
      assert_receive {:stub_opened, stub, _command}

      :ok = BB.Parameter.set(StubBot, [:camera, :width], 321)

      assert_receive {:bb, [:param_rejected, :camera, :width],
                      %Message{payload: %BB.Parameter.Rejected{} = rejected}}

      assert rejected.value == 321

      assert %UnsupportedFormat{reason: :invalid_dimensions} = rejected.error.reason

      assert_parameter_put_back(640)
      assert_still_capturing_at(sensor, stub, session, 640)
    end

    test "a width the driver's options refuse is refused, and capture carries on at the old one" do
      # `-1` satisfies the parameter's `type: :integer` and is stored, then
      # fails the driver's `:pos_integer` before `handle_options/2` is reached.
      BB.subscribe(StubBot, [:param_rejected, :camera, :width])
      BB.subscribe(StubBot, [:param, :camera, :width])
      sensor = BB.Process.whereis(StubBot, :eye)

      {:ok, session} = Media.open(StubBot, :eye, format: @i420)
      assert_receive {:stub_opened, stub, _command}

      :ok = BB.Parameter.set(StubBot, [:camera, :width], -1)

      assert_receive {:bb, [:param_rejected, :camera, :width],
                      %Message{payload: %BB.Parameter.Rejected{} = rejected}}

      assert rejected.value == -1
      assert %Spark.Options.ValidationError{key: :width} = rejected.error.reason

      assert_parameter_put_back(640)
      assert_still_capturing_at(sensor, stub, session, 640)
    end
  end

  describe "starting on a parameter it cannot use" do
    test "refuses it, and starts capturing on the declared default instead" do
      stop_supervised!(StubBot)
      attach_rejected_handler()

      start_supervised!({StubBot, params: [camera: [width: 321]]})

      assert_receive {:rejected,
                      %{
                        path: [:camera, :width],
                        component: [:head, :eye],
                        reason: %UnsupportedFormat{reason: :invalid_dimensions}
                      }}

      assert {:ok, 640} = BB.Parameter.get(StubBot, [:camera, :width])

      {:ok, session} = Media.open(StubBot, :eye, format: @i420)
      assert_receive {:stub_opened, stub, {_executable, args, _opts}}
      assert "640x480" in args

      assert_still_capturing_at(BB.Process.whereis(StubBot, :eye), stub, session, 640)
    end
  end

  describe "losing its hub" do
    test "stops the driver, which traps exits and would otherwise outlive it" do
      sensor = BB.Process.whereis(StubBot, :eye)
      {:ok, hub} = BB.Camera.hub(StubBot, :eye)
      monitor = Process.monitor(sensor)

      Process.exit(hub, :kill)

      assert_receive {:DOWN, ^monitor, :process, ^sensor, :killed}
    end

    test "waits for its capture to exit before going down" do
      {:ok, _session} = Media.open(StubBot, :eye, format: @format)
      assert_receive {:stub_opened, stub, _command}

      sensor = BB.Process.whereis(StubBot, :eye)
      {:ok, hub} = BB.Camera.hub(StubBot, :eye)
      monitor = Process.monitor(sensor)

      Process.exit(hub, :kill)
      assert_receive {:stub_stop_requested, ^stub}

      # The driver is waiting in terminate/2 for a capture that cannot exit
      # before the stub does, so it cannot have gone down yet.
      refute_received {:DOWN, ^monitor, :process, ^sensor, _reason}

      :ok = StubBackend.exited(stub, 0)
      assert_receive {:DOWN, ^monitor, :process, ^sensor, :killed}
    end
  end

  describe "the ffmpeg command" do
    test "is built from the declared options without a shell" do
      {:ok, session} = Media.open(StubBot, :eye, format: @i420)
      assert_receive {:stub_opened, _stub, {executable, argv, _opts}}

      assert executable == "/nonexistent/ffmpeg"
      assert "-nostdin" in argv
      assert "Stub Camera" in argv
      assert "640x480" in argv
      assert "30" in argv
      assert "scale=640:480:out_range=full,format=yuv420p" in argv
      assert "rawvideo" in argv
      assert Enum.all?(argv, &is_binary/1)

      Media.close(session)
    end
  end

  # The refusal is published while the robot is starting, before anything can
  # subscribe to its pubsub, so the test hears about it through telemetry.
  defp attach_rejected_handler do
    test_pid = self()
    handler_id = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler_id,
      [:bb, :parameter, :rejected],
      fn _event, _measurements, metadata, _config -> send(test_pid, {:rejected, metadata}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  defp assert_parameter_put_back(width) do
    assert_receive {:bb, [:param, :camera, :width],
                    %Message{payload: %BB.Parameter.Changed{source: :rejected, new_value: ^width}}}

    assert {:ok, ^width} = BB.Parameter.get(StubBot, [:camera, :width])
  end

  defp assert_still_capturing_at(sensor, stub, session, width) do
    assert %{user_state: %{command: %{width: ^width}, capture: capture}} =
             :sys.get_state(sensor)

    assert is_pid(capture)
    refute_received {:stub_stop_requested, ^stub}

    image = raw_frame(width, 480)
    :ok = StubBackend.feed(stub, image)

    assert {:ok, %Message{payload: frame}} = Media.next(session, 5_000)
    assert {frame.width, frame.height, frame.data} == {width, 480, image}

    Media.close(session)
  end

  defp raw_frame(width, height) do
    {:ok, size} = Format.frame_size(@i420, width, height)

    :binary.copy(<<128>>, size)
  end
end
