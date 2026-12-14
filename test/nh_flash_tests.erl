%
% SPDX-License-Identifier: Apache-2.0 OR LGPL-2.1-or-later
%
-module(nh_flash_tests).

-include_lib("eunit/include/eunit.hrl").

%% There is no esp module off a device, which is what makes the rest of the
%% library testable here.
unavailable_off_device_test() ->
    ?assertNot(nh_flash:available()),
    ?assertEqual({error, no_flash_access}, nh_flash:read_metadata(<<"main.avm">>)).

%% `esp32init' records a path; `esp:partition_read/3' takes a label.
label_from_path_takes_the_last_component_test() ->
    ?assertEqual(<<"main.avm">>, nh_flash:label_from_path(<<"/dev/partition/by-name/main.avm">>)),
    ?assertEqual(<<"app_b.avm">>, nh_flash:label_from_path(<<"/dev/partition/by-name/app_b.avm">>)),
    ?assertEqual(<<"main.avm">>, nh_flash:label_from_path("/dev/partition/by-name/main.avm")).

label_from_path_handles_a_bare_label_test() ->
    ?assertEqual(<<"main.avm">>, nh_flash:label_from_path(<<"main.avm">>)),
    ?assertEqual(<<"main.avm">>, nh_flash:label_from_path(<<"/main.avm/">>)).

label_from_path_falls_back_rather_than_returning_nothing_test() ->
    ?assertEqual(<<"main.avm">>, nh_flash:label_from_path(<<"">>)),
    ?assertEqual(<<"main.avm">>, nh_flash:label_from_path(<<"///">>)).

%% NVS is unreadable off a device, so this is the default `esp32init' uses.
boot_partition_falls_back_to_the_default_test() ->
    ?assertEqual(<<"main.avm">>, nh_flash:boot_partition()).

%% Verification maps the signed range out of flash, so there is nothing to do
%% off a device.
verify_signature_needs_a_device_test() ->
    ?assertEqual({error, no_flash_access}, nh_flash:verify_signature(<<"main.avm">>, [])).

%% AtomVM switches processes by counting calls, so a walk of slow flash reads
%% that never waits stops everything else on the device. Seen from outside as
%% the process being scheduled out in `nh_flash:yield/2', which it is for each
%% 16 KB of the archive.
read_metadata_lets_other_processes_run_test() ->
    Archive = nh_packbeam_tests:packbeam([{description, binary:copy(<<"a">>, 60000)}]),
    start_fake_esp(<<Archive/binary, (binary:copy(<<16#FF>>, 8192))/binary>>),
    Self = self(),
    Reader = spawn_link(fun() ->
        receive
            go -> Self ! {metadata, nh_flash:read_metadata(<<"main.avm">>)}
        end
    end),
    try
        1 = erlang:trace(Reader, true, [running]),
        Reader ! go,
        {ok, Metadata} =
            receive
                {metadata, Result} -> Result
            end,

        ?assertEqual(
            nh_metadata:hex(crypto:hash(sha256, Archive)), maps:get(avm_sha256, Metadata)
        ),
        ?assertEqual(byte_size(Archive) div 16384, yields(Reader, trace_delivered(Reader), 0))
    after
        stop_fake_esp()
    end.

trace_delivered(Pid) ->
    Ref = erlang:trace_delivered(Pid),
    receive
        {trace_delivered, Pid, Ref} -> ok
    end.

yields(Pid, ok, Count) ->
    receive
        {trace, Pid, out, {nh_flash, yield, 2}} -> yields(Pid, ok, Count + 1);
        {trace, Pid, _, _} -> yields(Pid, ok, Count)
    after 0 -> Count
    end.

%% `nh_flash' calls `esp' by name and there is none off a device, so this one
%% is loaded for a test and removed after it.
start_fake_esp(Flash) ->
    persistent_term:put(?MODULE, Flash),
    {ok, esp, Beam} = compile:forms([
        form("-module(esp)."),
        form("-export([partition_read/3])."),
        form(
            "partition_read(_Partition, Offset, Size) ->"
            "    {ok, binary:part(persistent_term:get(nh_flash_tests), Offset, Size)}."
        )
    ]),
    {module, esp} = code:load_binary(esp, "esp.erl", Beam),
    ok.

stop_fake_esp() ->
    true = code:delete(esp),
    _ = code:purge(esp),
    true = persistent_term:erase(?MODULE),
    ok.

form(Source) ->
    {ok, Tokens, _} = erl_scan:string(Source),
    {ok, Form} = erl_parse:parse_form(Tokens),
    Form.
