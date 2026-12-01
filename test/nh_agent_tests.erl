%
% SPDX-License-Identifier: Apache-2.0 OR LGPL-2.1-or-later
%
-module(nh_agent_tests).

-include_lib("eunit/include/eunit.hrl").

%% What NervesHub names an update with: the attempt's UUID.
-define(UPDATE_ID, <<"5f0c8a5e-2c1d-4f4b-9a37-1e6b2d7c9f10">>).
-define(LATER_UPDATE_ID, <<"9d2e7b41-6a3f-4c8e-b0d5-3f1a8c6e2b97">>).

%% A transport the test drives by hand: it records what the agent sends and lets
%% the test deliver socket events. Registered under its own name so the module
%% callbacks can reach it without the agent knowing it exists.
-export([open/1, send_text/2, close/1]).

open(Config) ->
    ?MODULE ! {opened, self(), Config},
    {ok, fake_handle}.

send_text(fake_handle, Frame) ->
    ?MODULE ! {sent, Frame},
    %% What the transport answers; a test can make it something else.
    application:get_env(?MODULE, send_reply, ok).

close(fake_handle) ->
    ?MODULE ! closed,
    ok.

setup() ->
    %% eunit runs every test in the same process, and a process may hold only one
    %% registered name — so drop whichever name the previous test module left on
    %% it before claiming this one. Its leftover messages go too, or this test
    %% reads them as its own.
    case erlang:process_info(self(), registered_name) of
        {registered_name, Name} -> unregister(Name);
        _ -> ok
    end,
    register(?MODULE, self()),
    %% An update armed by an earlier test is not one this test's agent armed.
    forget_armed(),
    flush(),
    ok.

forget_armed() ->
    case whereis(nh_armed) of
        undefined ->
            ok;
        Marker ->
            unregister(nh_armed),
            exit(Marker, kill),
            ok
    end.

flush() ->
    receive
        _ -> flush()
    after 0 -> ok
    end.

config(Extra) ->
    maps:merge(
        #{
            url => "wss://example.com/socket/websocket",
            identifier => <<"dev-1">>,
            transport => ?MODULE,
            handler => self(),
            metadata => nh_metadata:describe(
                #{name => <<"my_app">>, vsn => <<"1.2.3">>, description => <<"a test app">>},
                binary:copy(<<"ab">>, 32)
            )
        },
        Extra
    ).

%% The agent must not join until the socket says it is up.
joins_only_once_connected_test() ->
    setup(),
    {ok, Agent} = nh_agent:start(config(#{})),

    receive
        {opened, AgentPid, _} -> ?assertEqual(Agent, AgentPid)
    after 1000 -> ?assert(false)
    end,

    ?assertEqual(nothing_sent, next_sent(200)),

    Agent ! {websocket, fake_handle, connected},
    Frame = next_sent(1000),
    [_JoinRef, _Ref, Topic, Event, Payload] = json:decode(Frame),
    ?assertEqual(<<"device">>, Topic),
    ?assertEqual(<<"phx_join">>, Event),
    ?assertEqual(<<"my_app">>, maps:get(<<"atomvm_app_name">>, Payload)),

    nh_agent:stop(Agent).

%% atomvm_websocket_client's port answers a bare `not_connected' when the socket
%% closed under a queued send. A send that fails is reported, whatever shape the
%% failure takes, and the agent carries on rather than crashing its owner.
a_send_that_fails_in_any_shape_is_reported_test() ->
    setup(),
    {ok, Agent} = nh_agent:start(config(#{})),
    _ = next_opened(),
    ok = application:set_env(?MODULE, send_reply, not_connected),
    try
        Agent ! {websocket, fake_handle, connected},
        _Join = next_sent(1000),
        receive
            {nerves_hub, {send_failed, Reason}} -> ?assertEqual(not_connected, Reason)
        after 1000 -> ?assert(false)
        end,
        ?assert(is_process_alive(Agent))
    after
        application:unset_env(?MODULE, send_reply)
    end,
    nh_agent:stop(Agent).

%% The whole reason the agent watches for `connected' rather than joining once:
%% a Phoenix channel does not survive a socket reconnect.
rejoins_on_every_connection_test() ->
    setup(),
    {ok, Agent} = nh_agent:start(config(#{reconnect_backoff => {10, 20}})),
    _ = next_opened(),

    Agent ! {websocket, fake_handle, connected},
    First = json:decode(next_sent(1000)),

    Agent ! {websocket, fake_handle, {closed, disconnected}},
    ?assertEqual(closed, next_closed()),
    _ = next_opened(),
    Agent ! {websocket, fake_handle, connected},
    Second = json:decode(next_sent(1000)),

    ?assertEqual(<<"phx_join">>, lists:nth(4, First)),
    ?assertEqual(<<"phx_join">>, lists:nth(4, Second)),
    %% A new join reference, so a late reply to the old join cannot be mistaken
    %% for this one.
    ?assertNotEqual(lists:nth(1, First), lists:nth(1, Second)),

    nh_agent:stop(Agent).

sends_heartbeats_test() ->
    setup(),
    {ok, Agent} = nh_agent:start(config(#{heartbeat_ms => 100})),
    _ = next_opened(),

    Agent ! {websocket, fake_handle, connected},
    _Join = next_sent(1000),

    Heartbeat = json:decode(next_sent(1000)),
    ?assertEqual(null, lists:nth(1, Heartbeat)),
    ?assertEqual(<<"phoenix">>, lists:nth(3, Heartbeat)),
    ?assertEqual(<<"heartbeat">>, lists:nth(4, Heartbeat)),

    nh_agent:stop(Agent).

%% Incoming traffic must not starve the heartbeat. With a `receive ... after'
%% timeout it would: every message would reset the clock and the server would
%% eventually close a socket that looks busy.
traffic_does_not_starve_the_heartbeat_test() ->
    setup(),
    {ok, Agent} = nh_agent:start(config(#{heartbeat_ms => 300})),
    _ = next_opened(),

    Agent ! {websocket, fake_handle, connected},
    _Join = next_sent(1000),

    %% Chatter at a shorter interval than the heartbeat, for longer than one.
    Noise = json:encode([null, null, <<"device">>, <<"noise">>, #{}]),
    [
        begin
            Agent ! {websocket, fake_handle, {text, iolist_to_binary(Noise)}},
            timer:sleep(50)
        end
     || _ <- lists:seq(1, 10)
    ],

    Frame = json:decode(next_sent(1000)),
    ?assertEqual(<<"heartbeat">>, lists:nth(4, Frame)),

    nh_agent:stop(Agent).

surfaces_join_and_messages_test() ->
    setup(),
    {ok, Agent} = nh_agent:start(config(#{})),
    _ = next_opened(),

    Agent ! {websocket, fake_handle, connected},
    Frame = json:decode(next_sent(1000)),
    [JoinRef, Ref | _] = Frame,

    Reply = json:encode([
        JoinRef,
        Ref,
        <<"device">>,
        <<"phx_reply">>,
        #{
            <<"status">> => <<"ok">>, <<"response">> => #{}
        }
    ]),
    Agent ! {websocket, fake_handle, {text, iolist_to_binary(Reply)}},
    ?assertMatch({joined, _}, next_event(1000)),

    Update = json:encode([
        JoinRef,
        null,
        <<"device">>,
        <<"update">>,
        #{
            <<"firmware_url">> => <<"https://example.com/fw.bin">>
        }
    ]),
    Agent ! {websocket, fake_handle, {text, iolist_to_binary(Update)}},
    ?assertMatch({message, <<"update">>, #{<<"firmware_url">> := _}}, next_event(1000)),

    nh_agent:stop(Agent).

%% Pings are the transport's business; the agent only passes the interval on,
%% once a minute unless told otherwise rather than the IDF's every 10 s.
passes_the_ping_interval_to_the_transport_test() ->
    setup(),
    {ok, Default} = nh_agent:start(config(#{})),
    ?assertEqual(60000, maps:get(ping_interval_ms, next_opened())),
    nh_agent:stop(Default),

    {ok, Agent} = nh_agent:start(config(#{ping_interval_ms => 15000})),
    ?assertEqual(15000, maps:get(ping_interval_ms, next_opened())),
    nh_agent:stop(Agent).

%% NervesHub names the library from the User-Agent (`<name>/<version>`), and
%% the version written in the agent has to be the one the app file says.
names_itself_to_the_transport_test() ->
    setup(),
    {ok, Agent} = nh_agent:start(config(#{})),
    UserAgent = maps:get(user_agent, next_opened()),
    nh_agent:stop(Agent),
    {ok, [{application, _, App}]} = file:consult("src/nerves_hub_link_atomvm_esp32.app.src"),
    Vsn = list_to_binary(proplists:get_value(vsn, App)),
    ?assertEqual(<<"nerves_hub_link_atomvm_esp32/", Vsn/binary>>, UserAgent).

%% ------------------------------------------------------------------- helpers

next_opened() ->
    receive
        {opened, _, Config} -> Config
    after 1000 -> erlang:error(never_opened)
    end.

%% Frames sent before now, so the next one read is what comes after.
drain_sent() ->
    case next_sent(50) of
        nothing_sent -> ok;
        _Frame -> drain_sent()
    end.

next_closed() ->
    receive
        closed -> closed
    after 1000 -> never_closed
    end.

next_sent(Timeout) ->
    receive
        {sent, Frame} -> Frame
    after Timeout -> nothing_sent
    end.

next_event(Timeout) ->
    receive
        {nerves_hub, Event} -> Event
    after Timeout -> no_event
    end.

%% Joins and returns {Agent, JoinRef}.
join(Config) ->
    setup(),
    {ok, Agent} = nh_agent:start(config(Config)),
    _ = next_opened(),
    Agent ! {websocket, fake_handle, connected},
    [JoinRef, Ref | _] = json:decode(next_sent(1000)),
    Reply = json:encode([
        JoinRef,
        Ref,
        <<"device">>,
        <<"phx_reply">>,
        #{<<"status">> => <<"ok">>, <<"response">> => #{}}
    ]),
    Agent ! {websocket, fake_handle, {text, iolist_to_binary(Reply)}},
    ?assertMatch({joined, _}, next_event(1000)),
    _Interface = wait_for_event(<<"report_network_interface">>, 1000),
    {Agent, JoinRef}.

send_update(Agent, JoinRef, Payload) ->
    Frame = json:encode([JoinRef, null, <<"device">>, <<"update">>, Payload]),
    Agent ! {websocket, fake_handle, {text, iolist_to_binary(Frame)}}.

%% The download runs in its own process, and reports back. Off a device it
%% cannot write flash, so it fails immediately — which is the whole path from
%% the server's message to the failure reported back to the server.
an_available_update_is_downloaded_and_failures_reported_test() ->
    {Agent, JoinRef} = join(#{}),

    send_update(Agent, JoinRef, #{
        <<"update_available">> => true,
        <<"firmware_url">> => <<"http://example.com/fw.avm">>,
        <<"size">> => 1024,
        <<"checksum">> => <<"abc">>
    }),

    ?assertMatch({message, <<"update">>, _}, next_event(1000)),
    ?assertMatch({update_started, _Pid}, next_event(1000)),
    ?assertMatch({update_failed, no_flash_access}, next_event(2000)),

    %% Accepted first, and the failure then goes back to NervesHub rather than
    %% only to the log.
    Received = wait_for_event(<<"status_update">>, 2000),
    ?assertEqual(<<"received">>, maps:get(<<"status">>, Received)),
    Reported = wait_for_event(<<"status_update">>, 2000),
    ?assertEqual(<<"failed">>, maps:get(<<"status">>, Reported)),
    ?assertEqual(<<"no_flash_access">>, maps:get(<<"reason">>, Reported)),

    nh_agent:stop(Agent).

%% A resume is a sign of life: the download reconnected and asked for the
%% rest. The owner hears where it resumed from.
a_resumed_download_is_not_given_up_test() ->
    {Agent, JoinRef} = join(#{updater => nh_ota_resumed, download_idle_ms => 200}),

    send_update(Agent, JoinRef, #{
        <<"update_available">> => true,
        <<"firmware_url">> => <<"http://example.com/fw.avm">>,
        <<"size">> => 1024,
        <<"checksum">> => <<"abc">>
    }),
    ?assertMatch({message, <<"update">>, _}, next_event(1000)),
    ?assertMatch({update_started, _}, next_event(1000)),
    ?assertEqual({download_resumed, 4096}, next_event(1000)),
    ?assertEqual({update_ready, <<"alt.avm">>}, next_event(1000)),

    nh_agent:stop(Agent).

%% A device on a slow link sets the download's deadlines from the agent's
%% config; left out, the downloader's defaults stand.
the_download_options_come_from_the_config_test() ->
    Test = self(),
    Probe = spawn(fun Forward() ->
        receive
            stop ->
                ok;
            Message ->
                Test ! Message,
                Forward()
        end
    end),
    true = register(nh_ota_opts_probe, Probe),
    Update = #{
        <<"update_available">> => true,
        <<"firmware_url">> => <<"http://example.com/fw.avm">>,
        <<"size">> => 1024,
        <<"checksum">> => <<"abc">>
    },
    Opts = fun(Config) ->
        {Agent, JoinRef} = join(Config#{updater => nh_ota_opts}),
        send_update(Agent, JoinRef, Update),
        receive
            {opts, O} ->
                nh_agent:stop(Agent),
                O
        after 1000 -> erlang:error(no_update)
        end
    end,
    Set = Opts(#{download_resume_after_ms => 30000, download_resumes => 5}),
    ?assertMatch(#{resume_after_ms := 30000, resumes := 5}, Set),
    Default = Opts(#{}),
    ?assertNot(is_map_key(resume_after_ms, Default)),
    ?assertNot(is_map_key(resumes, Default)),
    Probe ! stop.

%% Asked to, the socket closes for the download: what the download says goes
%% back to NervesHub once the device has joined again.
a_socket_closed_for_the_download_reports_after_the_next_join_test() ->
    {Agent, JoinRef} = join(#{keep_open_above => never, update_retry_backoff => {100, 100}}),

    send_update(Agent, JoinRef, #{
        <<"update_available">> => true,
        <<"firmware_url">> => <<"http://example.com/fw.avm">>,
        <<"size">> => 1024,
        <<"checksum">> => <<"abc">>
    }),

    ?assertMatch({message, <<"update">>, _}, next_event(1000)),
    %% Off a device there is no block to measure.
    ?assertEqual({download_socket, closed, undefined}, next_event(1000)),
    ?assertMatch({update_started, _Pid}, next_event(1000)),
    ?assertMatch({update_failed, no_flash_access}, next_event(2000)),

    %% Accepted first, before the socket closes for the download.
    Received = wait_for_event(<<"status_update">>, 2000),
    ?assertEqual(<<"received">>, maps:get(<<"status">>, Received)),

    %% the socket was closed for the download and reopened after it
    ?assertEqual(closed, next_closed()),
    _ = next_opened(),

    %% and the failure goes back to NervesHub once it has joined again
    Agent ! {websocket, fake_handle, connected},
    [JoinRef2, Ref2 | _] = json:decode(next_sent(1000)),
    ok = reply(Agent, JoinRef2, Ref2, <<"device">>),
    Reported = wait_for_event(<<"status_update">>, 2000),
    ?assertEqual(<<"failed">>, maps:get(<<"status">>, Reported)),
    ?assertEqual(<<"no_flash_access">>, maps:get(<<"reason">>, Reported)),

    nh_agent:stop(Agent).

%% With room for two TLS sessions the socket stays open, and off a device there
%% is no heap to measure, so any threshold keeps it open.
a_socket_with_room_stays_open_for_the_download_test() ->
    {Agent, JoinRef} = join(#{keep_open_above => 60000}),

    send_update(Agent, JoinRef, #{
        <<"update_available">> => true,
        <<"firmware_url">> => <<"http://example.com/fw.avm">>,
        <<"size">> => 1024,
        <<"checksum">> => <<"abc">>
    }),
    ?assertMatch({message, <<"update">>, _}, next_event(1000)),
    ?assertEqual({download_socket, open, undefined}, next_event(1000)),
    ?assertMatch({update_started, _Pid}, next_event(1000)),
    ?assertMatch({update_failed, no_flash_access}, next_event(2000)),
    _Received = wait_for_event(<<"status_update">>, 1000),
    Reported = wait_for_event(<<"status_update">>, 1000),
    ?assertEqual(<<"no_flash_access">>, maps:get(<<"reason">>, Reported)),

    nh_agent:stop(Agent).

%% NervesHub offers an update again only on a join. With the socket open
%% throughout, progress and the failure go out at once, and then it
%% reconnects so that the next join asks again.
a_failure_with_the_socket_open_reconnects_after_reporting_test() ->
    {Agent, JoinRef} = join(#{
        updater => nh_ota_progress_failed, update_retry_backoff => {200, 200}
    }),

    send_update(Agent, JoinRef, #{
        <<"update_available">> => true,
        <<"firmware_url">> => <<"http://example.com/fw.avm">>,
        <<"size">> => 1024,
        <<"checksum">> => <<"abc">>
    }),
    ?assertMatch({message, <<"update">>, _}, next_event(1000)),
    ?assertMatch({update_started, _Pid}, next_event(1000)),

    Progress = wait_for_event(<<"update_progress">>, 1000),
    ?assertEqual(42, maps:get(<<"value">>, Progress)),

    ?assertMatch({update_failed, no_flash_access}, next_event(2000)),
    Reported = wait_for_event(<<"status_update">>, 1000),
    ?assertEqual(<<"no_flash_access">>, maps:get(<<"reason">>, Reported)),

    receive
        closed -> ok
    after 3000 -> erlang:error(never_rejoined)
    end,
    _ = next_opened(),

    nh_agent:stop(Agent).

%% Closed for the download, the socket opens again at once after a failure:
%% the download that needed its memory is over, and closed, the device would be
%% out of reach for the whole backoff. The same firmware, offered on that join,
%% is held until the backoff is over, and then the device joins again to ask.
a_failure_with_the_socket_closed_reopens_at_once_and_holds_the_offer_test() ->
    {Agent, JoinRef} = join(#{
        keep_open_above => never,
        updater => nh_ota_progress_failed,
        update_retry_backoff => {600, 600}
    }),
    send_update(Agent, JoinRef, update()),
    ?assertEqual(closed, next_closed()),
    wait_for_notice({update_failed, '_'}, 1000),
    Failed = erlang:monotonic_time(millisecond),
    _ = next_opened(),
    ?assert(erlang:monotonic_time(millisecond) - Failed < 300),

    drain_sent(),
    Agent ! {websocket, fake_handle, connected},
    [JoinRef2, Ref2 | _] = json:decode(next_sent(1000)),
    ok = reply(Agent, JoinRef2, Ref2, <<"device">>),
    ?assertEqual(<<"failed">>, maps:get(<<"status">>, wait_for_event(<<"status_update">>, 1000))),
    send_update(Agent, JoinRef2, update()),
    wait_for_notice({update_ignored, backing_off}, 1000),

    %% after the backoff (600 to 900 ms), it joins again to be offered it
    receive
        closed -> ok
    after 2000 -> erlang:error(never_rejoined)
    end,
    _ = next_opened(),

    nh_agent:stop(Agent).

%% With the socket open too, the firmware that failed is not downloaded again
%% before the backoff is over, however it comes to be offered.
the_same_firmware_is_held_during_the_backoff_test() ->
    {Agent, JoinRef} = join(#{
        updater => nh_ota_progress_failed, update_retry_backoff => {5000, 5000}
    }),
    send_update(Agent, JoinRef, update()),
    wait_for_notice({update_failed, '_'}, 1000),
    flush_events(),

    %% the same firmware at a fresh presigned URL
    send_update(Agent, JoinRef, (update())#{
        <<"firmware_url">> => <<"http://example.com/fw.avm?X-Amz-Signature=2">>
    }),
    ?assertMatch({message, <<"update">>, _}, next_event(1000)),
    ?assertEqual({update_ignored, backing_off}, next_event(1000)),
    ?assertEqual(no_event, next_event(300)),

    nh_agent:stop(Agent).

%% Lost during the backoff, the connection's own reconnect comes while the
%% firmware is still held; the rejoin at the end of the backoff still asks.
the_rejoin_outlives_a_lost_connection_test() ->
    {Agent, JoinRef} = join(#{
        updater => nh_ota_progress_failed,
        update_retry_backoff => {600, 600},
        reconnect_backoff => {10, 20}
    }),
    send_update(Agent, JoinRef, update()),
    wait_for_notice({update_failed, '_'}, 1000),

    Agent ! {websocket, fake_handle, {closed, disconnected}},
    ?assertEqual(closed, next_closed()),
    _ = next_opened(),
    drain_sent(),
    Agent ! {websocket, fake_handle, connected},
    [JoinRef2, Ref2 | _] = json:decode(next_sent(1000)),
    ok = reply(Agent, JoinRef2, Ref2, <<"device">>),

    receive
        closed -> ok
    after 2000 -> erlang:error(never_rejoined)
    end,
    _ = next_opened(),

    nh_agent:stop(Agent).

%% Each failure in a row waits longer before the next join.
failures_in_a_row_wait_longer_test() ->
    {Agent, JoinRef} = join(#{
        updater => nh_ota_progress_failed, update_retry_backoff => {200, 10000}
    }),
    First = fail_and_rejoin(Agent, JoinRef),
    [JoinRef2, Ref2 | _] = json:decode(next_sent(1000)),
    ok = reply(Agent, JoinRef2, Ref2, <<"device">>),
    flush_events(),
    Second = fail_and_rejoin(Agent, JoinRef2),
    %% 200 to 300 ms, then 400 to 600: the second always longer.
    ?assert(First >= 200),
    ?assert(Second > First + 50),

    nh_agent:stop(Agent).

%% How long from the failure until the socket closed to join again.
fail_and_rejoin(Agent, JoinRef) ->
    send_update(Agent, JoinRef, update()),
    wait_for_notice({update_failed, '_'}, 1000),
    Failed = erlang:monotonic_time(millisecond),
    receive
        closed -> ok
    after 5000 -> erlang:error(never_rejoined)
    end,
    Took = erlang:monotonic_time(millisecond) - Failed,
    _ = next_opened(),
    Agent ! {websocket, fake_handle, connected},
    Took.

update() ->
    #{
        <<"update_available">> => true,
        <<"firmware_url">> => <<"http://example.com/fw.avm">>,
        <<"size">> => 1024,
        <<"checksum">> => <<"abc">>
    }.

%% The application frees its memory before the download starts.
before_update_runs_before_the_download_test() ->
    Self = self(),
    {Agent, JoinRef} = join(#{
        before_update => fun() ->
            Self ! before_update,
            ok
        end
    }),

    send_update(Agent, JoinRef, #{
        <<"update_available">> => true,
        <<"firmware_url">> => <<"http://example.com/fw.avm">>,
        <<"size">> => 1024,
        <<"checksum">> => <<"abc">>
    }),
    receive
        before_update -> ok
    after 1000 -> erlang:error(no_before_update)
    end,
    ?assertMatch({message, <<"update">>, _}, next_event(1000)),
    ?assertMatch({update_started, _Pid}, next_event(1000)),

    nh_agent:stop(Agent).

keep_open_needs_a_block_that_large_test() ->
    ?assertNot(nh_agent:keep_open(never, 100000)),
    ?assertNot(nh_agent:keep_open(never, undefined)),
    ?assert(nh_agent:keep_open(60000, undefined)),
    ?assert(nh_agent:keep_open(60000, 60000)),
    ?assertNot(nh_agent:keep_open(60000, 59999)).

%% Once an update is written and armed, NervesHub -- still seeing the old
%% firmware -- offers it again on the next join. Downloading it would write
%% into the other slot, by then the previous firmware: the one a failed update
%% has to go back to. Until the reboot, an armed update is busy.
an_armed_update_is_not_downloaded_again_test() ->
    {Agent, JoinRef} = join(#{updater => nh_ota_resumed}),

    %% a download that finishes and arms the other slot
    send_update(Agent, JoinRef, #{
        <<"update_available">> => true,
        <<"firmware_url">> => <<"http://example.com/fw.avm">>,
        <<"size">> => 1024,
        <<"checksum">> => <<"abc">>
    }),
    wait_for_notice({update_ready, <<"alt.avm">>}, 2000),
    flush_events(),

    send_update(Agent, JoinRef, #{
        <<"update_available">> => true,
        <<"firmware_url">> => <<"http://example.com/fw.avm">>,
        <<"size">> => 1024,
        <<"checksum">> => <<"abc">>
    }),
    ?assertMatch({message, <<"update">>, _}, next_event(1000)),
    %% The owner hears why: the reboot it put off is what stands in the way.
    ?assertEqual({update_ignored, armed}, next_event(1000)),
    ?assertEqual(no_event, next_event(300)),

    nh_agent:stop(Agent).

%% Applied by hand, an update while another is armed is refused the same way,
%% and so is asking for one.
an_armed_update_refuses_a_manual_apply_and_a_request_test() ->
    Update = #{
        <<"update_available">> => true,
        <<"firmware_url">> => <<"http://example.com/fw.avm">>,
        <<"size">> => 1024,
        <<"checksum">> => <<"abc">>
    },
    {Agent, JoinRef} = join(#{updater => nh_ota_resumed, updates => manual}),
    send_update(Agent, JoinRef, Update),
    ?assertMatch({message, <<"update">>, _}, next_event(1000)),
    ok = nerves_hub_link:apply_update(Agent, Update),
    wait_for_notice({update_ready, <<"alt.avm">>}, 2000),
    flush_events(),

    ok = nerves_hub_link:apply_update(Agent, Update),
    ?assertEqual({update_decision_ignored, armed}, next_event(1000)),
    ?assertEqual({error, armed}, nerves_hub_link:request_update(Agent)),

    nh_agent:stop(Agent).

%% A `before_update' that does not return `ok' is an update that does not
%% happen: the owner and NervesHub hear it failed, and the agent carries on.
a_failing_before_update_fails_the_update_test() ->
    {Agent, JoinRef} = join(#{before_update => fun() -> {error, busy} end}),

    send_update(Agent, JoinRef, #{
        <<"update_available">> => true,
        <<"firmware_url">> => <<"http://example.com/fw.avm">>,
        <<"size">> => 1024,
        <<"checksum">> => <<"abc">>
    }),
    ?assertMatch({message, <<"update">>, _}, next_event(1000)),
    ?assertEqual({update_failed, {before_update, {error, busy}}}, next_event(1000)),
    _Received = wait_for_event(<<"status_update">>, 1000),
    Failed = wait_for_event(<<"status_update">>, 1000),
    ?assertEqual(<<"before_update_failed">>, maps:get(<<"reason">>, Failed)),
    ?assert(is_process_alive(Agent)),

    nh_agent:stop(Agent).

%% A download that starts again each resume does not queue a `started' each
%% time: NervesHub hears the latest of each status.
a_status_held_while_closed_is_kept_once_test() ->
    {Agent, JoinRef} = join(#{keep_open_above => never, updater => nh_ota_restarted}),

    send_update(Agent, JoinRef, #{
        <<"update_available">> => true,
        <<"firmware_url">> => <<"http://example.com/fw.avm">>,
        <<"size">> => 1024,
        <<"checksum">> => <<"abc">>
    }),
    ?assertEqual(<<"received">>, maps:get(<<"status">>, wait_for_event(<<"status_update">>, 1000))),
    wait_for_notice({update_ready, <<"alt.avm">>}, 2000),

    ?assertEqual(closed, next_closed()),
    _ = next_opened(),
    Agent ! {websocket, fake_handle, connected},
    [JoinRef2, Ref2 | _] = json:decode(next_sent(1000)),
    ok = reply(Agent, JoinRef2, Ref2, <<"device">>),
    Statuses = statuses(),
    ?assertEqual([<<"started">>, <<"completed">>], Statuses),

    nh_agent:stop(Agent).

%% The statuses sent until nothing is for a moment.
statuses() ->
    case next_sent(300) of
        nothing_sent ->
            [];
        Frame ->
            case json:decode(Frame) of
                [_, _, _, <<"status_update">>, #{<<"status">> := Status}] -> [Status | statuses()];
                _Other -> statuses()
            end
    end.

%% With the socket closed for the download, what the download had to say goes
%% once the device has joined again, in order.
statuses_made_while_closed_go_after_the_next_join_test() ->
    {Agent, JoinRef} = join(#{keep_open_above => never, updater => nh_ota_resumed}),

    send_update(Agent, JoinRef, #{
        <<"update_available">> => true,
        <<"firmware_url">> => <<"http://example.com/fw.avm">>,
        <<"size">> => 1024,
        <<"checksum">> => <<"abc">>
    }),
    ?assertEqual(<<"received">>, maps:get(<<"status">>, wait_for_event(<<"status_update">>, 1000))),
    wait_for_notice({update_ready, <<"alt.avm">>}, 2000),

    %% reopened once armed; joining sends what was held
    ?assertEqual(closed, next_closed()),
    _ = next_opened(),
    Agent ! {websocket, fake_handle, connected},
    [JoinRef2, Ref2 | _] = json:decode(next_sent(1000)),
    ok = reply(Agent, JoinRef2, Ref2, <<"device">>),
    ?assertEqual(
        <<"completed">>, maps:get(<<"status">>, wait_for_event(<<"status_update">>, 1000))
    ),

    nh_agent:stop(Agent).

%% Armed is not running. The join after the socket opens again finds the new
%% slot pending, but the device has not booted it: committing then would drop
%% the slot a failed boot goes back to, and tell NervesHub the old firmware
%% validated the new.
an_armed_update_is_not_committed_on_the_next_join_test() ->
    ok = nh_ota_fake_esp:start(),
    {Agent, JoinRef} = join(#{
        esp => nh_ota_fake_esp, keep_open_above => never, updater => nh_ota_armed
    }),

    send_update(Agent, JoinRef, update()),
    ?assertEqual(<<"received">>, maps:get(<<"status">>, wait_for_event(<<"status_update">>, 1000))),
    wait_for_notice({update_ready, <<"alt.avm">>}, 2000),
    ?assertEqual(closed, next_closed()),
    _ = next_opened(),
    Agent ! {websocket, fake_handle, connected},
    [JoinRef2, Ref2 | _] = json:decode(next_sent(1000)),
    ok = reply(Agent, JoinRef2, Ref2, <<"device">>),
    wait_for_notice({joined, '_'}, 1000),
    ?assertNot(lists:member({firmware_committed, <<"alt.avm">>}, events())),

    Nvs = nh_ota_fake_esp:nvs(),
    ?assertEqual(<<"alt.avm">>, maps:get({nerves_hub, pending_slot}, Nvs)),
    ?assertEqual(<<"main.avm">>, maps:get({nerves_hub, previous_slot}, Nvs)),

    nh_agent:stop(Agent),
    nh_ota_fake_esp:stop().

%% An agent started again before the reboot finds the update armed, not on
%% trial: the device still runs what it had. Taken for a trial, it would count
%% a boot that never happened, commit the update on the first join, and
%% download the next offer over the slot the device runs from.
an_armed_update_outlives_an_agent_restart_test() ->
    ok = nh_ota_fake_esp:start(),
    Config = #{esp => nh_ota_fake_esp, updater => nh_ota_armed},
    {Agent, JoinRef} = join(Config),
    send_update(Agent, JoinRef, update()),
    wait_for_notice({update_ready, <<"alt.avm">>}, 2000),
    nh_agent:stop(Agent),
    flush_events(),
    drain_sent(),

    {ok, Agent2} = nh_agent:start(config(Config)),
    %% The owner may be new too: it hears the reboot is still waiting.
    ?assertEqual({update_ready, <<"alt.avm">>}, next_event(1000)),
    _ = next_opened(),
    Agent2 ! {websocket, fake_handle, connected},
    [JoinRef2, Ref2 | _] = json:decode(next_sent(1000)),
    ok = reply(Agent2, JoinRef2, Ref2, <<"device">>),
    wait_for_notice({joined, '_'}, 1000),
    send_update(Agent2, JoinRef2, update()),
    Events = events(),
    ?assert(lists:member({update_ignored, armed}, Events)),
    ?assertNot(lists:member({firmware_committed, <<"alt.avm">>}, Events)),

    Nvs = nh_ota_fake_esp:nvs(),
    ?assertEqual(<<"alt.avm">>, maps:get({nerves_hub, pending_slot}, Nvs)),
    ?assertEqual(<<"main.avm">>, maps:get({nerves_hub, previous_slot}, Nvs)),
    ?assertNot(maps:is_key({nerves_hub, boot_attempts}, Nvs)),

    nh_agent:stop(Agent2),
    nh_ota_fake_esp:stop().

%% A marker with nothing pending is left from an update committed or reverted
%% since: the agent carries on as for any boot, and drops it.
a_marker_with_nothing_pending_is_dropped_test() ->
    ok = nh_ota_fake_esp:start(),
    setup(),
    Marker = spawn(fun() ->
        receive
            stop -> ok
        end
    end),
    true = register(nh_armed, Marker),
    {ok, Agent} = nh_agent:start(config(#{esp => nh_ota_fake_esp})),
    _ = next_opened(),
    ?assertEqual(undefined, whereis(nh_armed)),

    nh_agent:stop(Agent),
    nh_ota_fake_esp:stop().

%% NervesHub ends an update as abandoned when the device joins without
%% `currently_downloading_uuid'. A device with nothing inflight leaves it out.
an_idle_join_names_no_download_test() ->
    setup(),
    {ok, Agent} = nh_agent:start(config(#{})),
    _ = next_opened(),
    {_JoinRef, _Ref, Params} = next_join(Agent),
    ?assertNot(is_map_key(<<"currently_downloading_uuid">>, Params)),
    ?assertNot(is_map_key(<<"current_update_id">>, Params)),

    nh_agent:stop(Agent).

%% The download runs on its own connection, so it carries on through a lost
%% socket; the join on reconnecting says which firmware it is getting.
a_join_during_a_download_names_its_firmware_test() ->
    {Agent, JoinRef} = join(#{updater => nh_ota_waiting, reconnect_backoff => {10, 20}}),
    send_update(Agent, JoinRef, update(<<"fw-uuid">>)),
    wait_for_notice({update_started, '_'}, 1000),

    Agent ! {websocket, fake_handle, {closed, disconnected}},
    ?assertEqual(closed, next_closed()),
    _ = next_opened(),
    drain_sent(),
    {_JoinRef2, _Ref2, Params} = next_join(Agent),
    ?assertEqual(<<"fw-uuid">>, maps:get(<<"currently_downloading_uuid">>, Params)),

    nh_agent:stop(Agent).

%% Written and armed is still inflight to NervesHub until the device joins
%% running it. The socket closed for the download opens again before the reboot,
%% and that join names the firmware too.
a_join_while_armed_names_the_firmware_test() ->
    {Agent, JoinRef} = join(#{keep_open_above => never, updater => nh_ota_resumed}),
    send_update(Agent, JoinRef, update(<<"fw-uuid">>)),
    wait_for_notice({update_ready, <<"alt.avm">>}, 2000),

    ?assertEqual(closed, next_closed()),
    _ = next_opened(),
    drain_sent(),
    {_JoinRef2, _Ref2, Params} = next_join(Agent),
    ?assertEqual(<<"fw-uuid">>, maps:get(<<"currently_downloading_uuid">>, Params)),

    nh_agent:stop(Agent).

%% An agent started again before the reboot finds the update armed, and its
%% joins name that firmware as the first agent's did.
an_agent_started_again_while_armed_names_the_firmware_test() ->
    ok = nh_ota_fake_esp:start(),
    Config = #{esp => nh_ota_fake_esp, updater => nh_ota_armed},
    {Agent, JoinRef} = join(Config),
    send_update(Agent, JoinRef, update(<<"fw-uuid">>)),
    wait_for_notice({update_ready, <<"alt.avm">>}, 2000),
    nh_agent:stop(Agent),
    flush_events(),
    drain_sent(),

    {ok, Agent2} = nh_agent:start(config(Config)),
    _ = next_opened(),
    {_JoinRef2, _Ref2, Params} = next_join(Agent2),
    ?assertEqual(<<"fw-uuid">>, maps:get(<<"currently_downloading_uuid">>, Params)),

    nh_agent:stop(Agent2),
    nh_ota_fake_esp:stop().

%% With the socket open, NervesHub hears the failure at once, and the join the
%% device makes to be offered an update again is a device with nothing inflight.
a_rejoin_after_a_failure_names_no_download_test() ->
    {Agent, JoinRef} = join(#{
        updater => nh_ota_progress_failed, update_retry_backoff => {200, 200}
    }),
    send_update(Agent, JoinRef, update(<<"fw-uuid">>)),
    wait_for_notice({update_failed, '_'}, 1000),
    ?assert(lists:member(<<"failed">>, statuses())),

    ?assertEqual(closed, next_closed()),
    _ = next_opened(),
    {_JoinRef2, _Ref2, Params} = next_join(Agent),
    ?assertNot(is_map_key(<<"currently_downloading_uuid">>, Params)),

    nh_agent:stop(Agent).

%% Closed for the download, the socket's first join comes before the failure it
%% has to report, and still names the firmware: without it NervesHub would end
%% the update as abandoned, then hear it failed. Once the failure has gone, the
%% join after the backoff names nothing.
a_failure_while_closed_is_named_until_it_is_reported_test() ->
    {Agent, JoinRef} = join(#{
        keep_open_above => never,
        updater => nh_ota_progress_failed,
        update_retry_backoff => {300, 300}
    }),
    send_update(Agent, JoinRef, update(<<"fw-uuid">>)),
    ?assertEqual(closed, next_closed()),
    wait_for_notice({update_failed, '_'}, 1000),
    _ = next_opened(),
    drain_sent(),

    {JoinRef2, Ref2, Params} = next_join(Agent),
    ?assertEqual(<<"fw-uuid">>, maps:get(<<"currently_downloading_uuid">>, Params)),
    ok = reply(Agent, JoinRef2, Ref2, <<"device">>),
    ?assertEqual(<<"failed">>, maps:get(<<"status">>, wait_for_event(<<"status_update">>, 1000))),

    ?assertEqual(closed, next_closed()),
    _ = next_opened(),
    drain_sent(),
    {_JoinRef3, _Ref3, Rejoin} = next_join(Agent),
    ?assertNot(is_map_key(<<"currently_downloading_uuid">>, Rejoin)),

    nh_agent:stop(Agent).

update(Uuid) ->
    (update())#{<<"firmware_meta">> => #{<<"uuid">> => Uuid}}.

%% Brings the socket up and returns the device topic's join.
next_join(Agent) ->
    Agent ! {websocket, fake_handle, connected},
    [JoinRef, Ref, <<"device">>, <<"phx_join">>, Params] = json:decode(next_sent(1000)),
    {JoinRef, Ref, Params}.

%% ------------------------------------------------------------- update IDs

%% Every report about an update names it with the `update_id' it was sent with:
%% `received', `started', progress, `completed' and `failed'.
every_report_about_an_update_names_it_test() ->
    lists:foreach(
        fun({Updater, Kinds}) ->
            Reports = update_reports(#{updater => Updater}, named_update()),
            ?assertEqual({Updater, Kinds}, {Updater, [Kind || {Kind, _} <- Reports]}),
            ?assertEqual(
                {Updater, [?UPDATE_ID]},
                {Updater, lists:usort([maps:get(<<"update_id">>, P, none) || {_, P} <- Reports])}
            )
        end,
        [
            {nh_ota_restarted, [
                <<"received">>, <<"started">>, <<"started">>, <<"started">>, <<"completed">>
            ]},
            {nh_ota_resumed, [<<"received">>, progress, <<"completed">>]},
            {nh_ota_progress_failed, [<<"received">>, progress, <<"failed">>]}
        ]
    ).

%% A NervesHub that does not name its updates sends no `update_id', and one with
%% none to give may send `null'; NervesHub reads an empty one as none. Each is
%% reported without the key, rather than with it empty.
an_update_without_an_id_is_reported_without_one_test() ->
    lists:foreach(
        fun(Offer) ->
            Reports = update_reports(#{updater => nh_ota_resumed}, Offer),
            ?assertEqual([<<"received">>, progress, <<"completed">>], [K || {K, _} <- Reports]),
            ?assertEqual([], [P || {_, P} <- Reports, is_map_key(<<"update_id">>, P)])
        end,
        [
            update(<<"fw-uuid">>),
            (update(<<"fw-uuid">>))#{<<"update_id">> => null},
            (update(<<"fw-uuid">>))#{<<"update_id">> => <<>>}
        ]
    ).

%% The application's answer to an offer names it too: the latest offer it was
%% told of, and nothing when that offer named nothing.
an_answer_names_the_latest_offer_test() ->
    {Agent, JoinRef} = join(#{updates => manual}),

    send_update(Agent, JoinRef, named_update()),
    ?assertMatch({message, <<"update">>, _}, next_event(1000)),
    ok = nerves_hub_link:ignore_update(Agent, <<"on battery">>),
    ?assertEqual(
        #{
            <<"status">> => <<"ignored">>,
            <<"reason">> => <<"on battery">>,
            <<"update_id">> => ?UPDATE_ID
        },
        wait_for_event(<<"status_update">>, 1000)
    ),

    send_update(Agent, JoinRef, (named_update())#{<<"update_id">> => ?LATER_UPDATE_ID}),
    ?assertMatch({message, <<"update">>, _}, next_event(1000)),
    ok = nerves_hub_link:reschedule_update(Agent, 15, <<"busy">>),
    ?assertEqual(
        #{
            <<"status">> => <<"rescheduled">>,
            <<"delay_for">> => 15,
            <<"reason">> => <<"busy">>,
            <<"update_id">> => ?LATER_UPDATE_ID
        },
        wait_for_event(<<"status_update">>, 1000)
    ),

    send_update(Agent, JoinRef, update(<<"fw-uuid">>)),
    ?assertMatch({message, <<"update">>, _}, next_event(1000)),
    ok = nerves_hub_link:ignore_update(Agent, <<"on battery">>),
    ?assertEqual(
        #{<<"status">> => <<"ignored">>, <<"reason">> => <<"on battery">>},
        wait_for_event(<<"status_update">>, 1000)
    ),

    nh_agent:stop(Agent).

%% An answer is about the offer, not the update the agent has in hand: one
%% declined while another waits for the reboot names the one declined.
an_answer_while_armed_names_the_offer_test() ->
    {Agent, JoinRef} = join(#{updater => nh_ota_resumed, updates => manual}),
    ok = nerves_hub_link:apply_update(Agent, named_update()),
    wait_for_notice({update_ready, <<"alt.avm">>}, 2000),
    drain_sent(),

    send_update(Agent, JoinRef, (named_update())#{<<"update_id">> => ?LATER_UPDATE_ID}),
    ok = nerves_hub_link:ignore_update(Agent, <<"armed">>),
    Ignored = wait_for_event(<<"status_update">>, 1000),
    ?assertEqual(?LATER_UPDATE_ID, maps:get(<<"update_id">>, Ignored)),

    nh_agent:stop(Agent).

%% Each join that says which firmware is downloading also says which update, as
%% `current_update_id': NervesHub keeps that update rather than whichever it has
%% in progress.
a_join_during_a_download_names_its_update_test() ->
    {Agent, JoinRef} = join(#{updater => nh_ota_waiting, reconnect_backoff => {10, 20}}),
    send_update(Agent, JoinRef, named_update()),
    wait_for_notice({update_started, '_'}, 1000),

    Agent ! {websocket, fake_handle, {closed, disconnected}},
    ?assertEqual(closed, next_closed()),
    _ = next_opened(),
    drain_sent(),
    {_JoinRef2, _Ref2, Params} = next_join(Agent),
    ?assertEqual({<<"fw-uuid">>, ?UPDATE_ID}, inflight(Params)),

    nh_agent:stop(Agent).

%% An offer that does not name its update leaves `current_update_id' out of the
%% join, which still names the firmware.
a_join_for_an_update_without_an_id_names_only_the_firmware_test() ->
    {Agent, JoinRef} = join(#{updater => nh_ota_waiting, reconnect_backoff => {10, 20}}),
    send_update(Agent, JoinRef, (update(<<"fw-uuid">>))#{<<"update_id">> => null}),
    wait_for_notice({update_started, '_'}, 1000),

    Agent ! {websocket, fake_handle, {closed, disconnected}},
    ?assertEqual(closed, next_closed()),
    _ = next_opened(),
    drain_sent(),
    {_JoinRef2, _Ref2, Params} = next_join(Agent),
    ?assertEqual({<<"fw-uuid">>, none}, inflight(Params)),

    nh_agent:stop(Agent).

%% Armed, the update is not over until the reboot. The join on the socket
%% opening again names it, and so does the `completed' held for that join.
a_join_while_armed_names_the_update_test() ->
    {Agent, JoinRef} = join(#{keep_open_above => never, updater => nh_ota_resumed}),
    send_update(Agent, JoinRef, named_update()),
    wait_for_notice({update_ready, <<"alt.avm">>}, 2000),

    ?assertEqual(closed, next_closed()),
    _ = next_opened(),
    drain_sent(),
    {JoinRef2, Ref2, Params} = next_join(Agent),
    ?assertEqual({<<"fw-uuid">>, ?UPDATE_ID}, inflight(Params)),
    ok = reply(Agent, JoinRef2, Ref2, <<"device">>),
    Completed = wait_for_event(<<"status_update">>, 1000),
    ?assertEqual(
        {<<"completed">>, ?UPDATE_ID},
        {maps:get(<<"status">>, Completed), maps:get(<<"update_id">>, Completed)}
    ),

    nh_agent:stop(Agent).

%% An agent started again before the reboot gets the update's ID back from the
%% `nh_armed' marker, along with its firmware's UUID.
an_agent_started_again_while_armed_names_the_update_test() ->
    ok = nh_ota_fake_esp:start(),
    Config = #{esp => nh_ota_fake_esp, updater => nh_ota_armed},
    {Agent, JoinRef} = join(Config),
    send_update(Agent, JoinRef, named_update()),
    wait_for_notice({update_ready, <<"alt.avm">>}, 2000),
    nh_agent:stop(Agent),
    flush_events(),
    drain_sent(),

    {ok, Agent2} = nh_agent:start(config(Config)),
    _ = next_opened(),
    {_JoinRef2, _Ref2, Params} = next_join(Agent2),
    ?assertEqual({<<"fw-uuid">>, ?UPDATE_ID}, inflight(Params)),

    nh_agent:stop(Agent2),
    nh_ota_fake_esp:stop().

%% A failure while the socket was closed for the download goes on the join
%% after, naming its update, and that join names it too. Once NervesHub has
%% heard, the update is over, and the join after the backoff names nothing.
a_failure_while_closed_names_its_update_until_it_is_reported_test() ->
    {Agent, JoinRef} = join(#{
        keep_open_above => never,
        updater => nh_ota_progress_failed,
        update_retry_backoff => {300, 300}
    }),
    send_update(Agent, JoinRef, named_update()),
    ?assertEqual(closed, next_closed()),
    wait_for_notice({update_failed, '_'}, 1000),
    _ = next_opened(),
    drain_sent(),

    {JoinRef2, Ref2, Params} = next_join(Agent),
    ?assertEqual({<<"fw-uuid">>, ?UPDATE_ID}, inflight(Params)),
    ok = reply(Agent, JoinRef2, Ref2, <<"device">>),
    Failed = wait_for_event(<<"status_update">>, 1000),
    ?assertEqual(
        {<<"failed">>, ?UPDATE_ID},
        {maps:get(<<"status">>, Failed), maps:get(<<"update_id">>, Failed)}
    ),

    ?assertEqual(closed, next_closed()),
    _ = next_opened(),
    drain_sent(),
    {_JoinRef3, _Ref3, Rejoin} = next_join(Agent),
    ?assertEqual({none, none}, inflight(Rejoin)),

    nh_agent:stop(Agent).

named_update() ->
    (update(<<"fw-uuid">>))#{<<"update_id">> => ?UPDATE_ID}.

%% What a join says the device is working on: the firmware, and the update.
inflight(Params) ->
    {
        maps:get(<<"currently_downloading_uuid">>, Params, none),
        maps:get(<<"current_update_id">>, Params, none)
    }.

%% The reports an agent sends about one update, from the offer until the
%% download has had its say.
update_reports(Config, Offer) ->
    {Agent, JoinRef} = join(Config),
    send_update(Agent, JoinRef, Offer),
    Reports = reports(),
    nh_agent:stop(Agent),
    Reports.

%% Statuses and progress sent until the update ends, `completed' or `failed',
%% as `{Status, Payload}', and progress as `{progress, Payload}'. Read up to
%% the end rather than until a quiet moment: the fake downloads pause between
%% messages, and on a busy machine a pause can outlast any quiet moment short
%% enough to wait for.
reports() ->
    case next_sent(2000) of
        nothing_sent ->
            [];
        Frame ->
            case json:decode(Frame) of
                [_, _, _, <<"status_update">>, #{<<"status">> := Status} = Payload] when
                    Status =:= <<"completed">>; Status =:= <<"failed">>
                ->
                    [{Status, Payload}];
                [_, _, _, <<"status_update">>, #{<<"status">> := Status} = Payload] ->
                    [{Status, Payload} | reports()];
                [_, _, _, <<"update_progress">>, Payload] ->
                    [{progress, Payload} | reports()];
                _Other ->
                    reports()
            end
    end.

%% ------------------------------------------------------------- kept offers

%% An offer kept from before a restart: the first join names it, the download
%% waits for that join to be answered, and its reports name it too. Only the
%% first join starts it: a rejoin during the download names it again and
%% starts nothing more.
a_kept_offer_is_named_and_downloaded_once_joined_test() ->
    setup(),
    {ok, Agent} = nh_agent:start(
        config(#{
            resume_update => named_update(),
            updater => nh_ota_waiting,
            reconnect_backoff => {10, 20}
        })
    ),
    _ = next_opened(),
    {JoinRef, Ref, Params} = next_join(Agent),
    ?assertEqual({<<"fw-uuid">>, ?UPDATE_ID}, inflight(Params)),
    ?assertEqual(no_event, next_event(100)),

    ok = reply(Agent, JoinRef, Ref, <<"device">>),
    ?assertMatch({joined, _}, next_event(1000)),
    wait_for_notice({update_started, '_'}, 1000),
    Received = wait_for_event(<<"status_update">>, 1000),
    ?assertEqual(
        {<<"received">>, ?UPDATE_ID},
        {maps:get(<<"status">>, Received), maps:get(<<"update_id">>, Received)}
    ),

    Agent ! {websocket, fake_handle, {closed, disconnected}},
    ?assertEqual(closed, next_closed()),
    _ = next_opened(),
    drain_sent(),
    {JoinRef2, Ref2, Rejoin} = next_join(Agent),
    ?assertEqual({<<"fw-uuid">>, ?UPDATE_ID}, inflight(Rejoin)),
    ok = reply(Agent, JoinRef2, Ref2, <<"device">>),
    ?assertEqual([], [
        E
     || E <- events(), element(1, E) =/= joined, E =/= {disconnected, disconnected}
    ]),

    nh_agent:stop(Agent).

%% A kept offer does not go over an update armed for the next boot. The join
%% names the armed update, which is the one NervesHub has in progress, and the
%% kept offer is refused as `apply_update/2' would be.
a_kept_offer_waits_for_an_armed_update_test() ->
    ok = nh_ota_fake_esp:start(),
    Config = #{esp => nh_ota_fake_esp, updater => nh_ota_armed},
    {Agent, JoinRef} = join(Config),
    send_update(Agent, JoinRef, named_update()),
    wait_for_notice({update_ready, <<"alt.avm">>}, 2000),
    nh_agent:stop(Agent),
    flush_events(),
    drain_sent(),

    Kept = (update(<<"kept-uuid">>))#{<<"update_id">> => ?LATER_UPDATE_ID},
    {ok, Agent2} = nh_agent:start(config(Config#{resume_update => Kept})),
    _ = next_opened(),
    {JoinRef2, Ref2, Params} = next_join(Agent2),
    ?assertEqual({<<"fw-uuid">>, ?UPDATE_ID}, inflight(Params)),
    ok = reply(Agent2, JoinRef2, Ref2, <<"device">>),
    wait_for_notice({update_decision_ignored, armed}, 1000),

    nh_agent:stop(Agent2),
    nh_ota_fake_esp:stop().

%% The agent does not give up on a download sooner than the download's own
%% resumes allow: quiet for 400 ms is within two resumes of 200 ms each.
the_agent_waits_out_the_downloads_own_resumes_test() ->
    {Agent, JoinRef} = join(#{
        updater => nh_ota_quiet,
        download_idle_ms => 100,
        download_resume_after_ms => 200,
        download_resumes => 2
    }),
    send_update(Agent, JoinRef, update()),
    ?assertNot(lists:member({update_failed, download_stalled}, events_until_ready())),

    nh_agent:stop(Agent).

events_until_ready() ->
    case next_event(2000) of
        no_event -> erlang:error(never_ready);
        {update_ready, _} -> [];
        Event -> [Event | events_until_ready()]
    end.

%% Past what its resumes allow, a quiet download is still given up on.
a_download_quiet_past_its_resumes_is_given_up_test() ->
    {Agent, JoinRef} = join(#{
        updater => nh_ota_waiting,
        download_idle_ms => 100,
        download_resume_after_ms => 50,
        download_resumes => 1
    }),
    send_update(Agent, JoinRef, update()),
    wait_for_notice({update_failed, download_stalled}, 1000),

    nh_agent:stop(Agent).

%% Lost, not closed for the download, a connection keeps its backoff: the
%% download ending does not open it early.
a_connection_lost_during_the_download_keeps_its_backoff_test() ->
    {Agent, JoinRef} = join(#{
        keep_open_above => 60000, updater => nh_ota_resumed, reconnect_backoff => {1500, 1500}
    }),

    send_update(Agent, JoinRef, #{
        <<"update_available">> => true,
        <<"firmware_url">> => <<"http://example.com/fw.avm">>,
        <<"size">> => 1024,
        <<"checksum">> => <<"abc">>
    }),
    wait_for_notice({update_started, '_'}, 1000),
    Agent ! {websocket, fake_handle, {closed, disconnected}},
    ?assertEqual(closed, next_closed()),
    wait_for_notice({update_ready, <<"alt.avm">>}, 2000),
    receive
        {opened, _, _} -> erlang:error(opened_before_the_backoff)
    after 300 -> ok
    end,

    nh_agent:stop(Agent).

%% A connection lost while the download runs has a reconnect waiting, with its
%% backoff. The download ending leaves it to that reconnect, rather than open
%% the socket at once and a second on top of it.
a_connection_lost_during_the_download_is_opened_once_test() ->
    {Agent, JoinRef} = join(#{
        keep_open_above => 60000, updater => nh_ota_resumed, reconnect_backoff => {600, 600}
    }),

    send_update(Agent, JoinRef, #{
        <<"update_available">> => true,
        <<"firmware_url">> => <<"http://example.com/fw.avm">>,
        <<"size">> => 1024,
        <<"checksum">> => <<"abc">>
    }),
    wait_for_notice({update_started, '_'}, 1000),
    Agent ! {websocket, fake_handle, {closed, disconnected}},
    ?assertEqual(closed, next_closed()),

    wait_for_notice({update_ready, <<"alt.avm">>}, 2000),
    _ = next_opened(),
    receive
        {opened, _, _} -> erlang:error(opened_twice)
    after 800 -> ok
    end,

    nh_agent:stop(Agent).

wait_for_notice({Tag, '_'}, Timeout) ->
    case next_event(Timeout) of
        {Tag, _} -> ok;
        no_event -> erlang:error({no_notice, Tag});
        _Other -> wait_for_notice({Tag, '_'}, Timeout)
    end;
wait_for_notice(Notice, Timeout) ->
    case next_event(Timeout) of
        Notice -> ok;
        no_event -> erlang:error({no_notice, Notice});
        _Other -> wait_for_notice(Notice, Timeout)
    end.

flush_events() ->
    case next_event(100) of
        no_event -> ok;
        _ -> flush_events()
    end.

%% What the owner hears until it hears nothing for a moment.
events() ->
    case next_event(300) of
        no_event -> [];
        Event -> [Event | events()]
    end.

%% `update_available => false' is NervesHub saying there is nothing to do.
an_unavailable_update_starts_nothing_test() ->
    {Agent, JoinRef} = join(#{}),

    send_update(Agent, JoinRef, #{<<"update_available">> => false}),
    ?assertMatch({message, <<"update">>, _}, next_event(1000)),
    ?assertEqual(no_event, next_event(300)),

    nh_agent:stop(Agent).

%% An application that would rather decide for itself gets the message and
%% nothing else.
manual_updates_are_only_reported_test() ->
    {Agent, JoinRef} = join(#{updates => manual}),

    send_update(Agent, JoinRef, #{
        <<"update_available">> => true,
        <<"firmware_url">> => <<"http://example.com/fw.avm">>
    }),

    ?assertMatch({message, <<"update">>, _}, next_event(1000)),
    ?assertEqual(no_event, next_event(300)),

    nh_agent:stop(Agent).

%% Reads sent frames until one carries the named event.
wait_for_event(Event, Timeout) ->
    case next_sent(Timeout) of
        nothing_sent ->
            ?assert(false);
        Frame ->
            case json:decode(Frame) of
                [_, _, _, Event, Payload] -> Payload;
                _Other -> wait_for_event(Event, Timeout)
            end
    end.

%% ------------------------------------------------------------------ console

%% Joins both topics and answers both joins, returning the console's join ref.
join_with_console() ->
    join_with_console(#{}).

join_with_console(Extra) ->
    setup(),
    {ok, Agent} = nh_agent:start(config(Extra#{console => true})),
    _ = next_opened(),
    Agent ! {websocket, fake_handle, connected},

    [DeviceJoinRef, DeviceRef, _, _, _] = json:decode(next_sent(1000)),
    [ConsoleJoinRef, ConsoleRef, ConsoleTopic, _, _] = json:decode(next_sent(1000)),
    ?assertEqual(<<"console">>, ConsoleTopic),

    ok = reply(Agent, DeviceJoinRef, DeviceRef, <<"device">>),
    ?assertMatch({joined, _}, next_event(1000)),
    ok = reply(Agent, ConsoleJoinRef, ConsoleRef, <<"console">>),

    {Agent, ConsoleJoinRef}.

reply(Agent, JoinRef, Ref, Topic) ->
    Frame = json:encode([
        JoinRef,
        Ref,
        Topic,
        <<"phx_reply">>,
        #{<<"status">> => <<"ok">>, <<"response">> => #{}}
    ]),
    Agent ! {websocket, fake_handle, {text, iolist_to_binary(Frame)}},
    ok.

send_console(Agent, JoinRef, Event, Payload) ->
    Frame = json:encode([JoinRef, null, <<"console">>, Event, Payload]),
    Agent ! {websocket, fake_handle, {text, iolist_to_binary(Frame)}}.

%% A remote console is a capability, so it is asked for rather than assumed.
no_console_topic_unless_asked_for_test() ->
    setup(),
    {ok, Agent} = nh_agent:start(config(#{})),
    _ = next_opened(),
    Agent ! {websocket, fake_handle, connected},

    [_, _, Topic, <<"phx_join">>, _] = json:decode(next_sent(1000)),
    ?assertEqual(<<"device">>, Topic),
    ?assertEqual(nothing_sent, next_sent(300)),

    nh_agent:stop(Agent).

%% A console that says nothing until you type looks like one that is broken,
%% and the commands are not guessable.
joining_the_console_sends_a_banner_test() ->
    {Agent, _JoinRef} = join_with_console(),

    #{<<"data">> := Data} = wait_for_event(<<"up">>, 1000),
    ?assertMatch({_, _}, binary:match(Data, <<"help">>)),
    ?assertMatch({_, _}, binary:match(Data, nh_console:prompt())),

    nh_agent:stop(Agent).

keystrokes_are_echoed_back_test() ->
    {Agent, JoinRef} = join_with_console(),
    _Banner = wait_for_event(<<"up">>, 1000),

    send_console(Agent, JoinRef, <<"dn">>, #{<<"data">> => <<"info">>}),
    #{<<"data">> := Data} = wait_for_event(<<"up">>, 1000),
    ?assertEqual(<<"info">>, Data),

    nh_agent:stop(Agent).

%% The application's own commands answer on the console as the built-in ones do.
an_application_command_answers_on_the_console_topic_test() ->
    {Agent, JoinRef} = join_with_console(#{
        console_commands => [{<<"relays">>, <<"the relay states">>, fun(_) -> <<"r1 on">> end}]
    }),
    _Banner = wait_for_event(<<"up">>, 1000),

    send_console(Agent, JoinRef, <<"dn">>, #{<<"data">> => <<"relays\r">>}),
    #{<<"data">> := Data} = wait_for_event(<<"up">>, 1000),
    ?assertMatch({_, _}, binary:match(Data, <<"r1 on">>)),

    nh_agent:stop(Agent).

a_command_answers_on_the_console_topic_test() ->
    {Agent, JoinRef} = join_with_console(),
    _Banner = wait_for_event(<<"up">>, 1000),

    send_console(Agent, JoinRef, <<"dn">>, #{<<"data">> => <<"help\r">>}),
    Data = console_until_prompt(<<>>),

    ?assertMatch({_, _}, binary:match(Data, <<"reboot">>)),

    nh_agent:stop(Agent).

%% Only output longer than one piece is encoded in a helper process: one per
%% keystroke fragmented a device's memory.
only_long_output_is_encoded_in_a_helper_test() ->
    {Agent, JoinRef} = join_with_console(),
    _Banner = wait_for_event(<<"up">>, 1000),
    erlang:trace(Agent, true, [procs]),

    send_console(Agent, JoinRef, <<"dn">>, #{<<"data">> => <<"h">>}),
    ?assertEqual(#{<<"data">> => <<"h">>}, wait_for_event(<<"up">>, 1000)),
    ?assertEqual([], spawns(Agent)),

    %% `help' answers with more than one piece.
    send_console(Agent, JoinRef, <<"dn">>, #{<<"data">> => <<"elp\r">>}),
    Data = console_until_prompt(<<>>),
    ?assert(byte_size(Data) > 256),
    ?assertMatch([_], spawns(Agent)),

    erlang:trace(Agent, false, [procs]),
    nh_agent:stop(Agent).

%% The processes Agent spawned, as the trace has told so far.
spawns(Agent) ->
    receive
        {trace, Agent, spawn, Pid, _} -> [Pid | spawns(Agent)];
        {trace, Agent, _Event, _Info} -> spawns(Agent);
        {trace, Agent, _Event, _Info, _} -> spawns(Agent)
    after 100 -> []
    end.

%% Output longer than one piece arrives in several `up's; the prompt ends it.
console_until_prompt(Acc) ->
    #{<<"data">> := Data} = wait_for_event(<<"up">>, 1000),
    All = <<Acc/binary, Data/binary>>,
    case binary:match(Data, nh_console:prompt()) of
        nomatch -> console_until_prompt(All);
        _ -> All
    end.

restart_resets_the_session_rather_than_the_device_test() ->
    {Agent, JoinRef} = join_with_console(),
    _Banner = wait_for_event(<<"up">>, 1000),

    send_console(Agent, JoinRef, <<"restart">>, #{}),
    #{<<"data">> := Data} = wait_for_event(<<"up">>, 1000),
    ?assertMatch({_, _}, binary:match(Data, <<"Console restarted">>)),

    nh_agent:stop(Agent).

%% Quietly accepting bytes nothing will ever write would be worse than saying so.
file_transfer_is_declined_test() ->
    {Agent, JoinRef} = join_with_console(),
    _Banner = wait_for_event(<<"up">>, 1000),

    send_console(Agent, JoinRef, <<"file-data/start">>, #{<<"filename">> => <<"x">>}),
    #{<<"data">> := Data} = wait_for_event(<<"up">>, 1000),
    ?assertMatch({_, _}, binary:match(Data, <<"not supported">>)),

    nh_agent:stop(Agent).

%% Resizing a terminal is routine and must not read as an unhandled message.
window_size_is_accepted_quietly_test() ->
    {Agent, JoinRef} = join_with_console(),
    _Banner = wait_for_event(<<"up">>, 1000),

    send_console(Agent, JoinRef, <<"window_size">>, #{<<"height">> => 24, <<"width">> => 80}),
    ?assertEqual(nothing_sent, next_sent(300)),

    nh_agent:stop(Agent).

%% --------------------------------------------------------------- extensions

%% Joins device + extensions, answering both. Returns the extensions join ref.
%% What NervesHub advertises after the device joins: every extension it knows,
%% with the versions it speaks, newest first.
advert() ->
    #{
        <<"extensions">> => #{
            <<"health">> => [<<"0.0.1">>],
            <<"geo">> => [<<"0.0.1">>],
            <<"logging">> => [<<"0.1.0">>, <<"0.0.1">>]
        }
    }.

join_with_extensions(Enabled, AttachList) ->
    join_with_extensions(#{extensions => Enabled}, AttachList, advert()).

join_with_extensions(Enabled, AttachList, Advert) when not is_map(Enabled) ->
    join_with_extensions(#{extensions => Enabled}, AttachList, Advert);
join_with_extensions(Extra, AttachList, Advert) when is_map(Extra) ->
    setup(),
    {ok, Agent} = nh_agent:start(config(Extra)),
    _ = next_opened(),
    Agent ! {websocket, fake_handle, connected},

    %% Only the device topic joins on connect. The extensions topic waits to
    %% hear what NervesHub speaks.
    [DeviceJoinRef, DeviceRef, <<"device">>, _, _] = json:decode(next_sent(1000)),
    ?assertEqual(nothing_sent, next_sent(100)),

    ok = reply(Agent, DeviceJoinRef, DeviceRef, <<"device">>),
    ?assertMatch({joined, _}, next_event(1000)),
    _Interface = wait_for_event(<<"report_network_interface">>, 1000),

    send_device(Agent, DeviceJoinRef, <<"extensions:get">>, Advert),
    [ExtJoinRef, ExtRef, ExtTopic, <<"phx_join">>, Offered] = json:decode(next_sent(1000)),
    ?assertEqual(<<"extensions">>, ExtTopic),

    Frame = json:encode([
        ExtJoinRef,
        ExtRef,
        <<"extensions">>,
        <<"phx_reply">>,
        #{<<"status">> => <<"ok">>, <<"response">> => AttachList}
    ]),
    Agent ! {websocket, fake_handle, {text, iolist_to_binary(Frame)}},
    ?assertMatch({extensions_attached, _}, next_event(1000)),

    %% NervesHub waits for `<key>:attached' before it starts an extension, so
    %% each attached one is confirmed before anything else goes out.
    lists:foreach(
        fun(Name) ->
            [_, _, <<"extensions">>, Event, _] = json:decode(next_sent(1000)),
            ?assertEqual(<<Name/binary, ":attached">>, Event)
        end,
        AttachList
    ),

    {Agent, ExtJoinRef, Offered}.

send_extension(Agent, JoinRef, Event, Payload) ->
    Frame = json:encode([JoinRef, null, <<"extensions">>, Event, Payload]),
    Agent ! {websocket, fake_handle, {text, iolist_to_binary(Frame)}}.

no_extensions_topic_unless_any_are_enabled_test() ->
    setup(),
    {ok, Agent} = nh_agent:start(config(#{})),
    _ = next_opened(),
    Agent ! {websocket, fake_handle, connected},

    [_, _, <<"device">>, <<"phx_join">>, _] = json:decode(next_sent(1000)),
    ?assertEqual(nothing_sent, next_sent(300)),

    nh_agent:stop(Agent).

the_join_declares_what_the_device_offers_test() ->
    {Agent, _Ref, Offered} = join_with_extensions([health, geo], [<<"health">>]),

    ?assertEqual([<<"geo">>, <<"health">>], lists:sort(maps:keys(Offered))),
    ?assertEqual(<<"0.0.1">>, maps:get(<<"health">>, Offered)),

    nh_agent:stop(Agent).

a_health_check_is_answered_with_a_report_test() ->
    {Agent, Ref, _} = join_with_extensions([health], [<<"health">>]),

    send_extension(Agent, Ref, <<"health:check">>, #{}),
    Payload = wait_for_event(<<"health:report">>, 2000),

    ?assert(maps:is_key(<<"value">>, Payload)),
    ?assert(maps:is_key(<<"metrics">>, maps:get(<<"value">>, Payload))),

    nh_agent:stop(Agent).

%% The health report carries what the application says is raised, and a
%% callback that fails or answers nonsense reports nothing raised.
a_report_carries_the_applications_alarms_test() ->
    Alarms = #{<<"LowMemory">> => <<"largest free block 20000 bytes">>},
    lists:foreach(
        fun({Fun, Expected}) ->
            {Agent, Ref, _} = join_with_extensions(
                #{extensions => [health], alarms => Fun}, [<<"health">>], advert()
            ),
            send_extension(Agent, Ref, <<"health:check">>, #{}),
            Payload = wait_for_event(<<"health:report">>, 2000),
            ?assertEqual(Expected, maps:get(<<"alarms">>, maps:get(<<"value">>, Payload))),
            nh_agent:stop(Agent)
        end,
        [{fun() -> Alarms end, Alarms}, {fun() -> error(boom) end, #{}}, {fun() -> nope end, #{}}]
    ).

%% The platform asking for something it never turned on is not answered.
a_check_for_a_detached_extension_is_ignored_test() ->
    {Agent, Ref, _} = join_with_extensions([health, geo], [<<"geo">>]),

    send_extension(Agent, Ref, <<"health:check">>, #{}),
    ?assertEqual(nothing_sent, next_sent(500)),

    nh_agent:stop(Agent).

%% Sent on the extensions topic, and only when logging is attached.
%% Logging 0.0.1, for a NervesHub that speaks no newer: one line per message,
%% sent as it comes.
a_log_line_goes_out_on_the_extensions_topic_test() ->
    Advert = #{<<"extensions">> => #{<<"logging">> => [<<"0.0.1">>]}},
    {Agent, _Ref, Offered} = join_with_extensions([logging], [<<"logging">>], Advert),
    ?assertEqual(#{<<"logging">> => <<"0.0.1">>}, Offered),

    ok = nerves_hub_link:send_log(Agent, <<"info">>, <<"hello from the bench">>),
    Payload = wait_for_event(<<"logging:send">>, 2000),

    ?assertEqual(<<"info">>, maps:get(<<"level">>, Payload)),
    ?assertEqual(<<"hello from the bench">>, maps:get(<<"message">>, Payload)),
    ?assert(is_binary(maps:get(<<"time">>, maps:get(<<"meta">>, Payload)))),

    nh_agent:stop(Agent).

%% 0.1.0 when NervesHub speaks it: lines are held and go together.
log_lines_are_batched_when_nervesHub_speaks_0_1_0_test() ->
    {Agent, _Ref, Offered} = join_with_extensions(
        #{extensions => [logging], log_flush_ms => 200}, [<<"logging">>], advert()
    ),
    ?assertEqual(#{<<"logging">> => <<"0.1.0">>}, Offered),

    ok = nerves_hub_link:send_log(Agent, <<"info">>, <<"one">>),
    ok = nerves_hub_link:send_log(Agent, <<"warning">>, <<"two">>),
    #{<<"lines">> := Lines} = wait_for_event(<<"logging:send">>, 2000),

    ?assertEqual([<<"one">>, <<"two">>], [maps:get(<<"message">>, L) || L <- Lines]),
    ?assertEqual(<<"warning">>, maps:get(<<"level">>, lists:nth(2, Lines))),

    nh_agent:stop(Agent).

%% A full batch does not wait for the timer.
a_full_batch_goes_at_once_test() ->
    {Agent, _Ref, _} = join_with_extensions(
        #{extensions => [logging], log_flush_ms => 60000, log_buffer => 500},
        [<<"logging">>],
        advert()
    ),

    [
        ok = nerves_hub_link:send_log(Agent, <<"info">>, integer_to_binary(N))
     || N <- lists:seq(1, 100)
    ],
    #{<<"lines">> := Lines} = wait_for_event(<<"logging:send">>, 2000),
    ?assertEqual(100, length(Lines)),

    nh_agent:stop(Agent).

%% Long lines go in more than one batch, the rest at the next flush.
a_batch_stops_at_its_byte_limit_test() ->
    {Agent, _Ref, _} = join_with_extensions(
        #{extensions => [logging], log_flush_ms => 200}, [<<"logging">>], advert()
    ),

    Long = binary:copy(<<"x">>, nh_ext_logs:max_batch_bytes() div 2 + 1),
    [ok = nerves_hub_link:send_log(Agent, <<"info">>, Long) || _ <- [1, 2, 3]],
    #{<<"lines">> := First} = wait_for_event(<<"logging:send">>, 2000),
    #{<<"lines">> := Second} = wait_for_event(<<"logging:send">>, 2000),
    #{<<"lines">> := Third} = wait_for_event(<<"logging:send">>, 2000),
    ?assertEqual([1, 1, 1], [length(First), length(Second), length(Third)]),

    nh_agent:stop(Agent).

%% ------------------------------------------------------------ error reports

reports_advert() ->
    #{<<"extensions">> := Extensions} = advert(),
    #{<<"extensions">> => Extensions#{<<"error_reports">> => [<<"0.1.0">>]}}.

join_with_reports(Extra) ->
    join_with_extensions(
        maps:merge(#{extensions => [error_reports]}, Extra), [<<"error_reports">>], reports_advert()
    ).

%% Reports made within a second go together, NervesHub's rate.
error_reports_go_in_a_batch_test() ->
    {Agent, _Ref, Offered} = join_with_reports(#{}),
    ?assertEqual(#{<<"error_reports">> => <<"0.1.0">>}, Offered),

    ok = nerves_hub_link:report_error(Agent, error, first, #{}),
    ok = nerves_hub_link:report_error(Agent, error, second, #{context => #{step => 2}}),
    #{<<"reports">> := Reports} = wait_for_event(<<"error_reports:report">>, 2000),
    ?assertEqual([<<"first">>, <<"second">>], [maps:get(<<"reason">>, R) || R <- Reports]),
    ?assertEqual(<<"manual">>, maps:get(<<"source">>, hd(Reports))),

    nh_agent:stop(Agent).

%% A crash `nh_logger' sees is reported without the application doing anything.
a_crash_logged_is_reported_test() ->
    {Agent, _Ref, _} = join_with_reports(#{}),

    Format = "=CRASH REPORT====\n   initial call: ~s:~s/~B ~p ~p ~w ~B ~w ~B ~B ~p\n",
    Args = [worker, init, 1, self(), {exit, {connect_error, nxdomain}}, [], 0, [], 1, 1, []],
    ok = nh_logger:log(
        #{level => error, msg => {Format, Args}, timestamp => erlang:system_time(microsecond)},
        #{agent => Agent}
    ),
    #{<<"reports">> := [Report]} = wait_for_event(<<"error_reports:report">>, 2000),
    ?assertEqual(<<"exit">>, maps:get(<<"kind">>, Report)),
    ?assertEqual(<<"{connect_error,nxdomain}">>, maps:get(<<"reason">>, Report)),

    nh_agent:stop(Agent).

%% Without the extension enabled, a crash is only a log line.
reports_are_dropped_without_the_extension_test() ->
    {Agent, _Ref, _} = join_with_extensions(
        #{extensions => [logging], log_flush_ms => 60000}, [<<"logging">>], reports_advert()
    ),
    ok = nerves_hub_link:report_error(Agent, error, unseen, #{}),
    ?assertEqual(nothing_sent, next_sent(1500)),

    nh_agent:stop(Agent).

%% A crash loop keeps the newest reports and says how many went.
a_full_report_buffer_drops_the_oldest_test() ->
    {Agent, _Ref, _} = join_with_reports(#{report_buffer => 2}),

    [ok = nerves_hub_link:report_error(Agent, error, N, #{}) || N <- [one, two, three]],
    #{<<"reports">> := [Notice | Reports]} = wait_for_event(<<"error_reports:report">>, 2000),
    ?assertEqual(<<"dropped 1 reports">>, maps:get(<<"reason">>, Notice)),
    ?assertEqual([<<"two">>, <<"three">>], [maps:get(<<"reason">>, R) || R <- Reports]),

    nh_agent:stop(Agent).

%% A crash while the socket is down is the one most worth seeing.
reports_held_while_disconnected_go_on_attach_test() ->
    setup(),
    {ok, Agent} = nh_agent:start(config(#{extensions => [error_reports]})),
    _ = next_opened(),
    ok = nerves_hub_link:report_error(Agent, panic, before_connecting, #{}),

    Agent ! {websocket, fake_handle, connected},
    [DeviceJoinRef, DeviceRef, _, _, _] = json:decode(next_sent(1000)),
    ok = reply(Agent, DeviceJoinRef, DeviceRef, <<"device">>),
    _Interface = wait_for_event(<<"report_network_interface">>, 1000),
    send_device(Agent, DeviceJoinRef, <<"extensions:get">>, reports_advert()),
    [ExtJoinRef, ExtRef, _, _, _] = json:decode(next_sent(1000)),
    Frame = json:encode([
        ExtJoinRef,
        ExtRef,
        <<"extensions">>,
        <<"phx_reply">>,
        #{<<"status">> => <<"ok">>, <<"response">> => [<<"error_reports">>]}
    ]),
    Agent ! {websocket, fake_handle, {text, iolist_to_binary(Frame)}},

    #{<<"reports">> := [Report]} = wait_for_event(<<"error_reports:report">>, 1000),
    ?assertEqual(<<"before_connecting">>, maps:get(<<"reason">>, Report)),

    nh_agent:stop(Agent).

%% An error may be the last thing a device says: it does not wait for the timer.
an_error_line_goes_at_once_test() ->
    {Agent, _Ref, _} = join_with_extensions(
        #{extensions => [logging], log_flush_ms => 60000}, [<<"logging">>], advert()
    ),

    ok = nerves_hub_link:send_log(Agent, <<"info">>, <<"before">>),
    ok = nerves_hub_link:send_log(Agent, <<"error">>, <<"boom">>),
    #{<<"lines">> := Lines} = wait_for_event(<<"logging:send">>, 1000),
    ?assertEqual([<<"before">>, <<"boom">>], [maps:get(<<"message">>, L) || L <- Lines]),

    nh_agent:stop(Agent).

%% A burst of errors is not a message per line: NervesHub takes 5 a second and
%% would drop the rest. The first goes at once, the others together a moment
%% later.
a_burst_of_errors_goes_in_two_messages_test() ->
    {Agent, _Ref, _} = join_with_extensions(
        #{extensions => [logging], log_flush_ms => 60000}, [<<"logging">>], advert()
    ),

    [
        ok = nerves_hub_link:send_log(Agent, <<"error">>, integer_to_binary(N))
     || N <- lists:seq(1, 20)
    ],
    #{<<"lines">> := First} = wait_for_event(<<"logging:send">>, 1000),
    #{<<"lines">> := Second} = wait_for_event(<<"logging:send">>, 1000),
    ?assertEqual(20, length(First) + length(Second)),
    ?assertEqual(0, count_events(<<"logging:send">>, 500)),

    nh_agent:stop(Agent).

%% How many `Event's are sent before nothing is for `Timeout' ms.
count_events(Event, Timeout) ->
    case next_sent(Timeout) of
        nothing_sent ->
            0;
        Frame ->
            case json:decode(Frame) of
                [_, _, _, Event, _] -> 1 + count_events(Event, Timeout);
                _Other -> count_events(Event, Timeout)
            end
    end.

%% A restart on purpose asks first, so the lines that say why are not lost.
flush_logs_sends_what_is_waiting_test() ->
    {Agent, _Ref, _} = join_with_extensions(
        #{extensions => [logging], log_flush_ms => 60000}, [<<"logging">>], advert()
    ),

    ok = nerves_hub_link:send_log(Agent, <<"info">>, <<"restarting: test">>),
    ?assertEqual(ok, nerves_hub_link:flush_logs(Agent, 1000)),
    #{<<"lines">> := [Line]} = wait_for_event(<<"logging:send">>, 1000),
    ?assertEqual(<<"restarting: test">>, maps:get(<<"message">>, Line)),
    ?assertEqual({error, no_agent}, nerves_hub_link:flush_logs(no_such_agent, 100)),

    nh_agent:stop(Agent).

%% A download is when a board without PSRAM runs out of memory: what it logs
%% then goes at once.
lines_logged_during_a_download_go_at_once_test() ->
    {Agent, Ref, _} = join_with_extensions(
        #{
            extensions => [logging],
            log_flush_ms => 60000,
            updater => nh_ota_waiting
        },
        [<<"logging">>],
        advert()
    ),
    Frame = json:encode([
        Ref,
        null,
        <<"device">>,
        <<"update">>,
        #{
            <<"update_available">> => true,
            <<"firmware_url">> => <<"http://example.com/fw.avm">>,
            <<"size">> => 1024,
            <<"checksum">> => <<"abc">>
        }
    ]),
    Agent ! {websocket, fake_handle, {text, iolist_to_binary(Frame)}},
    Received = wait_for_event(<<"status_update">>, 1000),
    ?assertEqual(<<"received">>, maps:get(<<"status">>, Received)),

    ok = nerves_hub_link:send_log(Agent, <<"info">>, <<"downloading">>),
    #{<<"lines">> := [Line]} = wait_for_event(<<"logging:send">>, 1000),
    ?assertEqual(<<"downloading">>, maps:get(<<"message">>, Line)),

    nh_agent:stop(Agent).

%% ------------------------------------------------------------------ actions

send_device(Agent, JoinRef, Event) ->
    send_device(Agent, JoinRef, Event, #{}).

send_device(Agent, JoinRef, Event, Payload) ->
    Frame = json:encode([JoinRef, null, <<"device">>, Event, Payload]),
    Agent ! {websocket, fake_handle, {text, iolist_to_binary(Frame)}}.

%% Only the application knows what identifying looks like on its hardware.
identify_is_reported_to_the_application_test() ->
    {Agent, JoinRef} = join_device(),

    send_device(Agent, JoinRef, <<"identify">>),
    ?assertEqual(identify, next_event(1000)),

    %% and nothing is sent back: NervesHub asks, it does not wait for an answer
    ?assertEqual(nothing_sent, next_sent(300)),

    nh_agent:stop(Agent).

%% NervesHub never learns why a device vanished unless this arrives first.
reboot_announces_itself_before_going_test() ->
    {Agent, JoinRef} = join_device(#{reboot => manual}),

    send_device(Agent, JoinRef, <<"reboot">>),
    ?assertEqual(reboot_requested, next_event(1000)),

    [_, _, <<"device">>, Event, _] = json:decode(next_sent(1000)),
    ?assertEqual(<<"rebooting">>, Event),

    nh_agent:stop(Agent).

%% An application that would rather choose its moment gets the message and the
%% device stays up.
manual_reboot_leaves_the_device_running_test() ->
    {Agent, JoinRef} = join_device(#{reboot => manual}),

    send_device(Agent, JoinRef, <<"reboot">>),
    ?assertEqual(reboot_requested, next_event(1000)),
    _ = next_sent(1000),

    %% still answering afterwards
    ok = nerves_hub_link:update_progress(Agent, 42),
    [_, _, _, <<"update_progress">>, Payload] = json:decode(next_sent(1000)),
    ?assertEqual(42, maps:get(<<"value">>, Payload)),

    nh_agent:stop(Agent).

join_device() -> join_device(#{}).

join_device(Extra) ->
    setup(),
    {ok, Agent} = nh_agent:start(config(Extra)),
    _ = next_opened(),
    Agent ! {websocket, fake_handle, connected},
    [JoinRef, Ref | _] = json:decode(next_sent(1000)),
    ok = reply(Agent, JoinRef, Ref, <<"device">>),
    ?assertMatch({joined, _}, next_event(1000)),
    _Interface = wait_for_event(<<"report_network_interface">>, 1000),
    {Agent, JoinRef}.

%% ---------------------------------------------------------------- credentials

%% A crash prints the agent's state: the key and the secret must not be in it.
credentials_are_sealed_test() ->
    Config = nh_agent:seal(
        config(#{
            client_cert => {<<"CERT">>, <<"PRIVATE KEY">>},
            shared_secret => {<<"nhp_key">>, <<"SECRET">>}
        })
    ),
    Printed = lists:flatten(io_lib:format("~p", [Config])),
    ?assertEqual(nomatch, string:find(Printed, "PRIVATE KEY")),
    ?assertEqual(nomatch, string:find(Printed, "SECRET")).

%% Sealed or not, the transport gets the pair itself.
the_transport_gets_the_client_cert_test() ->
    setup(),
    Pair = {<<"cert">>, <<"key">>},
    lists:foreach(
        fun(Given) ->
            {ok, Agent} = nh_agent:start(config(#{client_cert => Given})),
            ?assertEqual(Pair, maps:get(client_cert, next_opened())),
            nh_agent:stop(Agent)
        end,
        [Pair, fun() -> Pair end]
    ).

%% A sealed secret still signs the connection.
a_sealed_shared_secret_signs_test() ->
    setup(),
    {ok, Agent} = nh_agent:start(
        config(#{shared_secret => fun() -> {<<"nhp_key">>, <<"secret">>} end})
    ),
    ?assertEqual(<<"nhp_key">>, header(<<"x-nh-key">>, next_opened())),
    nh_agent:stop(Agent).

%% ---------------------------------------------------------------- reconnecting

%% The transport must not reconnect on its own: it would replay headers signed
%% for the first connection, which NervesHub refuses after 90 seconds.
the_transport_is_told_not_to_reconnect_test() ->
    setup(),
    {ok, Agent} = nh_agent:start(config(#{})),
    Opened = next_opened(),
    ?assertEqual(true, maps:get(disable_auto_reconnect, Opened)),
    nh_agent:stop(Agent).

%% Each connection is signed when it is made. The wait is over a second so the
%% signing time, which is in seconds, has moved on.
a_reconnect_is_signed_afresh_test() ->
    setup(),
    {ok, Agent} = nh_agent:start(
        config(#{
            shared_secret => {<<"nhp_key">>, <<"secret">>},
            reconnect_backoff => {1100, 1100}
        })
    ),
    First = next_opened(),
    Agent ! {websocket, fake_handle, connected},
    _Join = next_sent(1000),

    Agent ! {websocket, fake_handle, {closed, disconnected}},
    ?assertEqual({disconnected, disconnected}, next_event(1000)),
    ?assertEqual(closed, next_closed()),
    Second =
        receive
            {opened, _, Config} -> Config
        after 3000 -> erlang:error(never_reopened)
        end,

    ?assertNotEqual(header(<<"x-nh-time">>, First), header(<<"x-nh-time">>, Second)),
    ?assertNotEqual(header(<<"x-nh-signature">>, First), header(<<"x-nh-signature">>, Second)),

    nh_agent:stop(Agent).

header(Name, #{headers := Headers}) ->
    {Name, Value} = lists:keyfind(Name, 1, Headers),
    Value.

%% A connection that never comes up is given up on and tried again, rather
%% than waited on forever.
a_connection_that_never_comes_up_is_retried_test() ->
    setup(),
    {ok, Agent} = nh_agent:start(
        config(#{connect_timeout_ms => 50, reconnect_backoff => {10, 20}})
    ),
    _ = next_opened(),

    ?assertEqual({transport_error, connect_timeout}, next_event(1000)),
    ?assertEqual(closed, next_closed()),
    _ = next_opened(),

    nh_agent:stop(Agent).

%% Before `connected', an error is the attempt failing, and is retried.
an_error_before_connecting_is_retried_test() ->
    setup(),
    {ok, Agent} = nh_agent:start(config(#{reconnect_backoff => {10, 20}})),
    _ = next_opened(),

    Agent ! {websocket, fake_handle, {error, {esp_tls, 1, 2, 3}}},
    ?assertMatch({transport_error, {esp_tls, _, _, _}}, next_event(1000)),
    _ = next_opened(),

    nh_agent:stop(Agent).

%% ------------------------------------------------------------ what it reports

the_join_says_which_protocol_it_speaks_test() ->
    setup(),
    {ok, Agent} = nh_agent:start(config(#{})),
    _ = next_opened(),
    Agent ! {websocket, fake_handle, connected},
    [_, _, <<"device">>, <<"phx_join">>, Payload] = json:decode(next_sent(1000)),

    ?assertEqual(<<"2.4.0">>, maps:get(<<"device_api_version">>, Payload)),
    ?assertEqual(
        #{<<"firmware_validated">> => true, <<"firmware_auto_revert_detected">> => false},
        maps:get(<<"meta">>, Payload)
    ),

    nh_agent:stop(Agent).

the_console_join_declines_file_transfer_test() ->
    setup(),
    {ok, Agent} = nh_agent:start(config(#{console => true})),
    _ = next_opened(),
    Agent ! {websocket, fake_handle, connected},
    _Device = next_sent(1000),
    [_, _, <<"console">>, <<"phx_join">>, Payload] = json:decode(next_sent(1000)),

    ?assertEqual(<<"1.0.0">>, maps:get(<<"console_version">>, Payload)),

    nh_agent:stop(Agent).

the_network_interface_is_reported_on_join_test() ->
    setup(),
    {ok, Agent} = nh_agent:start(config(#{network_interface => <<"eth0">>})),
    _ = next_opened(),
    Agent ! {websocket, fake_handle, connected},
    [JoinRef, Ref | _] = json:decode(next_sent(1000)),
    ok = reply(Agent, JoinRef, Ref, <<"device">>),

    ?assertEqual(
        #{<<"interface">> => <<"eth0">>}, wait_for_event(<<"report_network_interface">>, 1000)
    ),

    nh_agent:stop(Agent).

%% A device that moves between networks without restarting the agent says
%% which one it is on as it joins.
a_network_interface_function_is_asked_on_each_join_test() ->
    Key = {?MODULE, interface},
    persistent_term:put(Key, <<"eth0">>),
    setup(),
    {ok, Agent} = nh_agent:start(
        config(#{
            reconnect_backoff => {10, 20},
            network_interface => fun() -> persistent_term:get(Key) end
        })
    ),
    _ = next_opened(),
    Agent ! {websocket, fake_handle, connected},
    [JoinRef, Ref | _] = json:decode(next_sent(1000)),
    ok = reply(Agent, JoinRef, Ref, <<"device">>),
    ?assertEqual(
        #{<<"interface">> => <<"eth0">>}, wait_for_event(<<"report_network_interface">>, 1000)
    ),

    persistent_term:put(Key, <<"wwan0">>),
    Agent ! {websocket, fake_handle, {closed, disconnected}},
    ?assertEqual(closed, next_closed()),
    _ = next_opened(),
    Agent ! {websocket, fake_handle, connected},
    [JoinRef2, Ref2 | _] = json:decode(next_sent(1000)),
    ok = reply(Agent, JoinRef2, Ref2, <<"device">>),
    ?assertEqual(
        #{<<"interface">> => <<"wwan0">>}, wait_for_event(<<"report_network_interface">>, 1000)
    ),

    persistent_term:erase(Key),
    nh_agent:stop(Agent).

%% --------------------------------------------------------------------- scripts

run_script(Agent, JoinRef, Text) ->
    send_device(Agent, JoinRef, <<"scripts/run">>, #{<<"ref">> => <<"r1">>, <<"text">> => Text}),
    wait_for_event(<<"scripts/run">>, 2000).

a_script_runs_console_commands_test() ->
    {Agent, JoinRef} = join_device(),

    Result = run_script(Agent, JoinRef, <<"# how is it doing\nuptime\n\nhelp\n">>),

    ?assertEqual(<<"r1">>, maps:get(<<"ref">>, Result)),
    ?assertEqual(<<"completed">>, maps:get(<<"result">>, Result)),
    ?assertEqual(<<"ok">>, maps:get(<<"return">>, Result)),
    Output = maps:get(<<"output">>, Result),
    ?assertMatch({_, _}, binary:match(Output, <<"> uptime">>)),
    ?assertMatch({_, _}, binary:match(Output, <<"> help">>)),
    ?assertEqual(nomatch, binary:match(Output, <<"\r">>)),

    nh_agent:stop(Agent).

%% A script written for Nerves cannot run here, and says so.
a_script_that_is_not_commands_fails_test() ->
    {Agent, JoinRef} = join_device(),

    Result = run_script(Agent, JoinRef, <<"IO.puts(\"hi\")">>),

    ?assertEqual(<<"error">>, maps:get(<<"result">>, Result)),
    ?assertEqual(<<"unknown command">>, maps:get(<<"reason">>, Result)),

    nh_agent:stop(Agent).

%% Connecting code runs on every join; a reboot in it would never stop.
a_script_may_not_reboot_test() ->
    {Agent, JoinRef} = join_device(),

    Result = run_script(Agent, JoinRef, <<"uptime\nreboot">>),

    ?assertEqual(<<"error">>, maps:get(<<"result">>, Result)),
    ?assertMatch({_, _}, binary:match(maps:get(<<"reason">>, Result), <<"reboot">>)),

    nh_agent:stop(Agent).

%% ------------------------------------------------------ device-managed updates

%% The calls block, and this process is also the transport, so they are made
%% from another one.
async(Fun) ->
    Self = self(),
    spawn(fun() -> Self ! {async, Fun()} end).

async_result() ->
    receive
        {async, Result} -> Result
    after 2000 -> erlang:error(no_async_result)
    end.

check_for_update_asks_and_reports_the_answer_test() ->
    {Agent, JoinRef} = join_device(),

    async(fun() -> nerves_hub_link:check_for_update(Agent) end),
    ?assertEqual(#{}, wait_for_event(<<"check_update">>, 1000)),

    Meta = #{<<"version">> => <<"1.3.0">>},
    send_device(Agent, JoinRef, <<"update_available">>, #{
        <<"available">> => true, <<"firmware_meta">> => Meta
    }),
    ?assertEqual({ok, #{available => true, firmware_meta => Meta}}, async_result()),

    nh_agent:stop(Agent).

one_request_of_a_kind_at_a_time_test() ->
    {Agent, _JoinRef} = join_device(),

    async(fun() -> nerves_hub_link:check_for_update(Agent) end),
    _ = wait_for_event(<<"check_update">>, 1000),
    ?assertEqual({error, already_in_progress}, nerves_hub_link:check_for_update(Agent)),

    nh_agent:stop(Agent).

a_request_while_disconnected_is_refused_test() ->
    setup(),
    {ok, Agent} = nh_agent:start(config(#{})),
    _ = next_opened(),
    ?assertEqual({error, disconnected}, nerves_hub_link:request_update(Agent)),
    nh_agent:stop(Agent).

%% A pending request is answered when the connection goes, not left to time out.
a_disconnect_fails_what_was_pending_test() ->
    {Agent, _JoinRef} = join_device(#{reconnect_backoff => {60000, 60000}}),

    async(fun() -> nerves_hub_link:check_for_update(Agent) end),
    _ = wait_for_event(<<"check_update">>, 1000),
    Agent ! {websocket, fake_handle, {closed, disconnected}},

    ?assertEqual({error, disconnected}, async_result()),
    nh_agent:stop(Agent).

%% Asking is the decision, so the update is installed even with manual updates.
request_update_installs_what_comes_back_test() ->
    {Agent, JoinRef} = join_device(#{updates => manual}),

    async(fun() -> nerves_hub_link:request_update(Agent) end),
    ?assertEqual(#{}, wait_for_event(<<"request_update">>, 1000)),

    send_update(Agent, JoinRef, #{
        <<"update_available">> => true,
        <<"firmware_url">> => <<"http://example.com/fw.avm">>,
        <<"size">> => 1024,
        <<"checksum">> => <<"abc">>
    }),
    ?assertEqual(ok, async_result()),
    ?assertMatch({message, <<"update">>, _}, next_event(1000)),
    ?assertMatch({update_started, _}, next_event(1000)),

    nh_agent:stop(Agent).

a_rejected_request_says_why_test() ->
    {Agent, JoinRef} = join_device(),

    async(fun() -> nerves_hub_link:request_update(Agent) end),
    _ = wait_for_event(<<"request_update">>, 1000),
    send_device(Agent, JoinRef, <<"update_rejected">>, #{<<"reason">> => <<"no_update">>}),

    ?assertEqual({error, no_update}, async_result()),
    nh_agent:stop(Agent).

set_update_mode_is_answered_with_the_mode_test() ->
    {Agent, JoinRef} = join_device(),

    async(fun() -> nerves_hub_link:set_update_mode(Agent, device_managed) end),
    ?assertEqual(
        #{<<"mode">> => <<"device_managed">>}, wait_for_event(<<"set_update_mode">>, 1000)
    ),
    send_device(Agent, JoinRef, <<"update_mode">>, #{
        <<"mode">> => <<"device_managed">>, <<"managed_updates_allowed">> => true
    }),

    Expected = #{mode => device_managed, managed_updates_allowed => true},
    ?assertEqual({ok, Expected}, async_result()),
    ?assertEqual({ok, Expected}, nerves_hub_link:update_mode(Agent)),

    nh_agent:stop(Agent).

a_refused_mode_change_is_an_error_test() ->
    {Agent, JoinRef} = join_device(),

    async(fun() -> nerves_hub_link:set_update_mode(Agent, device_managed) end),
    _ = wait_for_event(<<"set_update_mode">>, 1000),
    send_device(Agent, JoinRef, <<"update_mode">>, #{
        <<"mode">> => <<"automatic">>,
        <<"managed_updates_allowed">> => false,
        <<"error">> => <<"not_permitted">>
    }),

    ?assertEqual({error, not_permitted}, async_result()),
    nh_agent:stop(Agent).

%% NervesHub reports the mode after every join, unasked.
the_mode_is_reported_to_the_application_test() ->
    {Agent, JoinRef} = join_device(),
    ?assertEqual({error, unknown}, nerves_hub_link:update_mode(Agent)),

    send_device(Agent, JoinRef, <<"update_mode">>, #{
        <<"mode">> => <<"automatic">>, <<"managed_updates_allowed">> => false
    }),
    ?assertEqual({update_mode, automatic, false}, next_event(1000)),

    nh_agent:stop(Agent).

%% -------------------------------------------------------------- manual updates

declining_an_update_tells_nervesHub_test() ->
    {Agent, _JoinRef} = join_device(#{updates => manual}),

    ok = nerves_hub_link:ignore_update(Agent, <<"on battery">>),
    ?assertEqual(
        #{<<"status">> => <<"ignored">>, <<"reason">> => <<"on battery">>},
        wait_for_event(<<"status_update">>, 1000)
    ),

    %% Minutes, the unit NervesHub's docs give for `delay_for'.
    ok = nerves_hub_link:reschedule_update(Agent, 15, <<"busy">>),
    ?assertEqual(
        #{<<"status">> => <<"rescheduled">>, <<"delay_for">> => 15, <<"reason">> => <<"busy">>},
        wait_for_event(<<"status_update">>, 1000)
    ),

    nh_agent:stop(Agent).

%% nerves_hub_link sends no reschedule shorter than 5 minutes, and nor does
%% this agent.
a_reschedule_is_never_shorter_than_five_minutes_test() ->
    {Agent, _JoinRef} = join_device(#{updates => manual}),

    lists:foreach(
        fun({Asked, Sent}) ->
            ok = nerves_hub_link:reschedule_update(Agent, Asked, <<"busy">>),
            ?assertEqual(
                {Asked, #{
                    <<"status">> => <<"rescheduled">>,
                    <<"delay_for">> => Sent,
                    <<"reason">> => <<"busy">>
                }},
                {Asked, wait_for_event(<<"status_update">>, 1000)}
            )
        end,
        [{0, 5}, {1, 5}, {4, 5}, {5, 5}]
    ),

    ?assertError(function_clause, nerves_hub_link:reschedule_update(Agent, -1, <<"busy">>)),

    nh_agent:stop(Agent).

%% ------------------------------------------------------- extension lifecycle

an_operator_can_detach_and_reattach_an_extension_test() ->
    {Agent, Ref, _} = join_with_extensions([health], [<<"health">>]),

    send_extension(Agent, Ref, <<"detach">>, #{<<"extensions">> => [<<"health">>]}),
    [_, _, <<"extensions">>, Detached, _] = json:decode(next_sent(1000)),
    ?assertEqual(<<"health:detached">>, Detached),

    %% and it stops answering
    send_extension(Agent, Ref, <<"health:check">>, #{}),
    ?assertEqual(nothing_sent, next_sent(300)),

    send_extension(Agent, Ref, <<"attach">>, #{<<"extensions">> => [<<"health">>]}),
    [_, _, <<"extensions">>, Attached, _] = json:decode(next_sent(1000)),
    ?assertEqual(<<"health:attached">>, Attached),

    send_extension(Agent, Ref, <<"health:check">>, #{}),
    _ = wait_for_event(<<"health:report">>, 2000),

    nh_agent:stop(Agent).

attaching_what_the_device_cannot_run_is_an_error_test() ->
    {Agent, Ref, _} = join_with_extensions([health], [<<"health">>]),

    send_extension(Agent, Ref, <<"attach">>, #{<<"extensions">> => [<<"local_shell">>]}),
    [_, _, <<"extensions">>, Event, Payload] = json:decode(next_sent(1000)),
    ?assertEqual(<<"local_shell:error">>, Event),
    ?assertEqual(#{<<"reason">> => <<"unknown_extension">>}, Payload),

    nh_agent:stop(Agent).

%% NervesHub answers a push for an extension it does not know with `detach'.
a_detach_reply_stops_the_extension_test() ->
    {Agent, Ref, _} = join_with_extensions([health], [<<"health">>]),

    send_extension(Agent, Ref, <<"health:check">>, #{}),
    [JoinRef, PushRef, <<"extensions">>, <<"health:report">>, _] = json:decode(next_sent(2000)),

    Reply = json:encode([
        JoinRef,
        PushRef,
        <<"extensions">>,
        <<"phx_reply">>,
        #{<<"status">> => <<"error">>, <<"response">> => <<"detach">>}
    ]),
    Agent ! {websocket, fake_handle, {text, iolist_to_binary(Reply)}},
    ?assertEqual({extension_detached, <<"health">>}, next_event(1000)),

    send_extension(Agent, Ref, <<"health:check">>, #{}),
    ?assertEqual(nothing_sent, next_sent(300)),

    nh_agent:stop(Agent).

%% An older NervesHub never advertises. The device joins anyway, with the
%% oldest version of each.
without_an_advert_the_extensions_join_anyway_test() ->
    setup(),
    {ok, Agent} = nh_agent:start(
        config(#{extensions => [logging, health], extensions_fallback_ms => 50})
    ),
    _ = next_opened(),
    Agent ! {websocket, fake_handle, connected},
    [JoinRef, Ref, <<"device">>, _, _] = json:decode(next_sent(1000)),
    ok = reply(Agent, JoinRef, Ref, <<"device">>),
    _Interface = wait_for_event(<<"report_network_interface">>, 1000),

    [_, _, <<"extensions">>, <<"phx_join">>, Offered] = json:decode(next_sent(1000)),
    ?assertEqual(#{<<"logging">> => <<"0.0.1">>, <<"health">> => <<"0.0.1">>}, Offered),

    nh_agent:stop(Agent).

%% Lines logged while disconnected are held, and go once logging is attached.
logs_held_while_disconnected_go_on_attach_test() ->
    setup(),
    {ok, Agent} = nh_agent:start(config(#{extensions => [logging], log_flush_ms => 60000})),
    _ = next_opened(),
    ok = nerves_hub_link:send_log(Agent, <<"info">>, <<"before connecting">>),

    Agent ! {websocket, fake_handle, connected},
    [DeviceJoinRef, DeviceRef, _, _, _] = json:decode(next_sent(1000)),
    ok = reply(Agent, DeviceJoinRef, DeviceRef, <<"device">>),
    _Interface = wait_for_event(<<"report_network_interface">>, 1000),
    send_device(Agent, DeviceJoinRef, <<"extensions:get">>, advert()),
    [ExtJoinRef, ExtRef, _, _, _] = json:decode(next_sent(1000)),
    Frame = json:encode([
        ExtJoinRef,
        ExtRef,
        <<"extensions">>,
        <<"phx_reply">>,
        #{<<"status">> => <<"ok">>, <<"response">> => [<<"logging">>]}
    ]),
    Agent ! {websocket, fake_handle, {text, iolist_to_binary(Frame)}},

    #{<<"lines">> := [Line]} = wait_for_event(<<"logging:send">>, 1000),
    ?assertEqual(<<"before connecting">>, maps:get(<<"message">>, Line)),

    nh_agent:stop(Agent).

%% ------------------------------------------------------------------ the trial

on_trial(Extra) ->
    ok = nh_ota_fake_esp:start(),
    ok = nh_ota_fake_esp:nvs_set_binary(nerves_hub, pending_slot, <<"alt.avm">>),
    ok = nh_ota_fake_esp:nvs_set_binary(nerves_hub, previous_slot, <<"main.avm">>),
    setup(),
    {ok, Agent} = nh_agent:start(config(maps:merge(#{esp => nh_ota_fake_esp}, Extra))),
    ?assertEqual({firmware_trial, <<"alt.avm">>, 1}, next_event(1000)),
    _ = next_opened(),
    Agent.

firmware_on_trial_joins_as_not_yet_validated_test() ->
    Agent = on_trial(#{}),
    Agent ! {websocket, fake_handle, connected},
    [_, _, <<"device">>, <<"phx_join">>, Payload] = json:decode(next_sent(1000)),

    ?assertEqual(false, maps:get(<<"firmware_validated">>, maps:get(<<"meta">>, Payload))),

    nh_agent:stop(Agent),
    nh_ota_fake_esp:stop().

%% Joining is what proves it. Rejoining afterwards says so.
joining_validates_firmware_on_trial_test() ->
    Agent = on_trial(#{reconnect_backoff => {10, 20}}),
    Agent ! {websocket, fake_handle, connected},
    [JoinRef, Ref | _] = json:decode(next_sent(1000)),
    ok = reply(Agent, JoinRef, Ref, <<"device">>),

    ?assertMatch({joined, _}, next_event(1000)),
    ?assertEqual({firmware_committed, <<"alt.avm">>}, next_event(1000)),
    ?assertEqual(#{}, wait_for_event(<<"firmware_validated">>, 1000)),

    Agent ! {websocket, fake_handle, {closed, disconnected}},
    _ = next_opened(),
    Agent ! {websocket, fake_handle, connected},
    Payload = wait_for_event(<<"phx_join">>, 1000),
    ?assertEqual(true, maps:get(<<"firmware_validated">>, maps:get(<<"meta">>, Payload))),

    nh_agent:stop(Agent),
    nh_ota_fake_esp:stop().

%% Firmware that cannot reach NervesHub in time goes back to what worked.
firmware_that_never_joins_is_reverted_test() ->
    Agent = on_trial(#{firmware_trial => #{join_timeout_ms => 50}, reboot => manual}),

    ?assertEqual({firmware_reverted, <<"main.avm">>}, next_event(1000)),
    Nvs = nh_ota_fake_esp:nvs(),
    ?assertEqual(<<"/dev/partition/by-name/main.avm">>, maps:get({atomvm, boot_path}, Nvs)),

    nh_agent:stop(Agent),
    nh_ota_fake_esp:stop().

%% And the firmware it went back to says why it is running.
a_reverted_device_reports_it_on_join_test() ->
    ok = nh_ota_fake_esp:start(),
    ok = nh_ota_fake_esp:nvs_set_binary(nerves_hub, reverted, <<"1">>),
    setup(),
    {ok, Agent} = nh_agent:start(config(#{esp => nh_ota_fake_esp})),
    _ = next_opened(),
    Agent ! {websocket, fake_handle, connected},
    [_, _, <<"device">>, <<"phx_join">>, Payload] = json:decode(next_sent(1000)),

    ?assertEqual(
        true, maps:get(<<"firmware_auto_revert_detected">>, maps:get(<<"meta">>, Payload))
    ),

    nh_agent:stop(Agent),
    nh_ota_fake_esp:stop().

%% Out of boots, reverted before it ever tries to connect.
the_last_boot_on_trial_reverts_at_start_test() ->
    ok = nh_ota_fake_esp:start(),
    ok = nh_ota_fake_esp:nvs_set_binary(nerves_hub, pending_slot, <<"alt.avm">>),
    ok = nh_ota_fake_esp:nvs_set_binary(nerves_hub, previous_slot, <<"main.avm">>),
    ok = nh_ota_fake_esp:nvs_set_binary(nerves_hub, boot_attempts, <<"3">>),
    setup(),
    {ok, Agent} = nh_agent:start(config(#{esp => nh_ota_fake_esp, reboot => manual})),

    ?assertEqual({firmware_reverted, <<"main.avm">>}, next_event(1000)),

    nh_agent:stop(Agent),
    nh_ota_fake_esp:stop().
