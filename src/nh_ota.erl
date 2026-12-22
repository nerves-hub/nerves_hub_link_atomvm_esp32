%
% SPDX-License-Identifier: Apache-2.0 OR LGPL-2.1-or-later
%

%%-----------------------------------------------------------------------------
%% @doc Applying a firmware update.
%%
%% NervesHub sends an `update' message naming a URL, a size and a SHA-256. This
%% downloads that archive into the slot the device is not running, checks it,
%% and points the boot path at it. Nothing reboots here — see `nh_slots' for the
%% slot model and `commit/0' and `revert/0' for what happens on the way back up.
%%
%% == Nothing is held in memory ==
%%
%% A packbeam is far larger than the heap an ESP32 has to spare, so the download
%% is streamed: `ahttp_client' hands back `{data, Ref, Bin}' as the socket
%% delivers it, each chunk is buffered only to a flash block, written, hashed
%% and dropped. Peak memory is one block, whatever the archive weighs.
%%
%% == What is checked, and when ==
%%
%% The digest is computed while writing rather than by reading the partition
%% back, so a download that was corrupted in flight is caught. The archive is
%% then read back from flash and walked, which catches a write that did not
%% land. Only after both does the boot path move.
%%
%% Order matters: until the boot path is written the device still boots what it
%% was running, so a failure at any earlier point costs nothing but the
%% download.
%%
%% == When the connection drops ==
%%
%% A download that fails part way is tried again, resuming from the last byte
%% received with a `Range' request, a few times with a growing pause between.
%% Only a failure another attempt would not fix — a 404, a flash write that
%% failed — ends it at once. A server that answers a `Range' request with the
%% whole archive gets it taken from the start, after erasing again.
%%
%% == On trial ==
%%
%% Arming an update puts it on trial. `begin_trial/1' counts each boot of it,
%% `commit/0' ends the trial once it has proved itself, and `revert/0' points
%% the device back at what it ran before. `nh_agent' drives all three.
%% @end
%%-----------------------------------------------------------------------------
-module(nh_ota).

-export([available/0, available/1, apply_update/1, apply_update/2]).
-export([start_update/2, start_update/3]).
-export([pending/0, pending/1, commit/0, commit/1, revert/0, revert/1]).
-export([begin_trial/1, begin_trial/2, reverted/0, reverted/1]).
-export([parse_url/1, digest_matches/2]).
-export([quiet_limit/1]).

%% Our own NVS namespace. `atomvm' belongs to the loader, and writing our
%% bookkeeping into it would be writing into someone else's keys.
-define(NVS_NAMESPACE, nerves_hub).
-define(NVS_PENDING, pending_slot).
-define(NVS_PREVIOUS, previous_slot).
-define(NVS_BOOT_ATTEMPTS, boot_attempts).
-define(NVS_REVERTED, reverted).

%% Buffered before each flash write. One erase sector, so writes stay aligned
%% and a chunky download does not turn into hundreds of tiny writes.
-define(BLOCK_SIZE, 4096).

-type update_result() :: {ok, binary()} | {error, term()}.

%% The three things here that only exist on a device: flash and NVS through
%% `esp', the download through `ahttp_client', and reading back what was
%% written through `nh_flash'. Each is a module name rather than a direct call,
%% so a test can hand over one that records what it was asked to do.
%%
%% Same idiom as `transport' in `nh_agent', and for the same reason: the
%% install path is the one place in this library where a mistake writes to
%% flash, and it was the least tested because none of it could run off a board.
-define(DEFAULT_ESP, esp).
-define(DEFAULT_HTTP, ahttp_client).
-define(DEFAULT_FLASH, nh_flash).

esp(Opts) -> maps:get(esp, Opts, ?DEFAULT_ESP).
http(Opts) -> maps:get(http, Opts, ?DEFAULT_HTTP).
flash(Opts) -> maps:get(flash, Opts, ?DEFAULT_FLASH).

%%-----------------------------------------------------------------------------
%% @doc Whether this platform can write flash at all.
%% @end
%%-----------------------------------------------------------------------------
-spec available() -> boolean().
available() -> available(#{}).

%%-----------------------------------------------------------------------------
%% @doc As `available/0', against a given `esp' module.
%% @end
%%-----------------------------------------------------------------------------
-spec available(map()) -> boolean().
available(Opts) ->
    Esp = esp(Opts),
    erlang:function_exported(Esp, partition_write, 3) andalso
        erlang:function_exported(Esp, partition_erase_range, 3).

%%-----------------------------------------------------------------------------
%% @equiv apply_update(Payload, #{})
%% @end
%%-----------------------------------------------------------------------------
-spec apply_update(map()) -> update_result().
apply_update(Payload) -> apply_update(Payload, #{}).

%%-----------------------------------------------------------------------------
%% @doc Download and install an update, returning the slot it was written to.
%%
%% `Payload' is what NervesHub sends: `firmware_url', `size' and `checksum'.
%% `Opts' may carry:
%%
%% <ul>
%%   <li>`progress', a function of one argument, called with a percentage as
%%       the download proceeds</li>
%%   <li>`started', a function of none, called as each connection begins</li>
%%   <li>`resumed', a function of one argument, called with the byte a
%%       download resumed from</li>
%%   <li>`resume_after_ms' and `resumes' (see `recv_loop/2')</li>
%%   <li>`slot', to override the target</li>
%% </ul>
%% @end
%%-----------------------------------------------------------------------------
-spec apply_update(map(), map()) -> update_result().
apply_update(Payload, Opts) ->
    case available(Opts) of
        false ->
            {error, no_flash_access};
        true ->
            case target_slot(Opts) of
                {ok, Slot} -> download_into(Slot, Payload, Opts);
                {error, _} = Error -> Error
            end
    end.

target_slot(Opts) ->
    case maps:get(slot, Opts, undefined) of
        undefined -> nh_slots:other((flash(Opts)):boot_partition());
        Slot -> {ok, Slot}
    end.

download_into(Slot, Payload, Opts) ->
    Url = maps:get(<<"firmware_url">>, Payload, maps:get(firmware_url, Payload, undefined)),
    Size = maps:get(<<"size">>, Payload, maps:get(size, Payload, undefined)),
    Checksum = maps:get(<<"checksum">>, Payload, maps:get(checksum, Payload, undefined)),
    Progress = maps:get(progress, Opts, fun(_Percent) -> ok end),

    case parse_url(Url) of
        {ok, Parsed} ->
            case check_size(Size) of
                ok ->
                    case check_fits(Slot, Size, Opts) of
                        ok -> fetch(Slot, Parsed, Size, Checksum, Progress, Opts);
                        {error, _} = Error -> Error
                    end;
                {error, _} = Error ->
                    Error
            end;
        {error, _} = Error ->
            Error
    end.

check_size(undefined) -> {error, {missing_update_field, size}};
check_size(Size) when is_integer(Size), Size > 0 -> ok;
check_size(Size) -> {error, {invalid_update_size, Size}}.

%% The archive must fit the slot it is about to overwrite. A device whose
%% partition table has slots smaller than the archive (a table older than the
%% application) would otherwise find out halfway through the download, with
%% the slot already half rewritten, and NervesHub would count a failed update.
%% Refused here, nothing is erased. Without a partition list to check against
%% (a platform without `esp:partition_list/0', or a slot it does not name), the
%% download goes ahead as before.
check_fits(Slot, Size, Opts) ->
    case slot_size(Slot, Opts) of
        {ok, SlotSize} when Size > SlotSize -> {error, {update_too_big, Size, SlotSize}};
        _ -> ok
    end.

slot_size(Slot, Opts) ->
    try apply(esp(Opts), partition_list, []) of
        Partitions when is_list(Partitions) ->
            case
                [S || {Label, _Type, _Subtype, _Address, S, _Props} <- Partitions, Label =:= Slot]
            of
                [SlotSize] -> {ok, SlotSize};
                _ -> unknown
            end;
        _ ->
            unknown
    catch
        _:_ -> unknown
    end.

%% Each sector is erased just before its block is written, not the whole
%% archive up front. An erase holds the CPU, and AtomVM's scheduler with it:
%% the ~460 KB of an archive erased at once stopped every process for
%% seconds, long enough for a call elsewhere in the application to time out.
%% A sector at a time spreads that over the download, a few
%% tens of milliseconds per block. Whatever is left of the old archive beyond
%% the new one is unreachable: a packbeam ends at its terminator and
%% `nh_packbeam:byte_length/1' stops there.
erase_sector(Slot, Offset, Opts) ->
    try apply(esp(Opts), partition_erase_range, [Slot, Offset, ?BLOCK_SIZE]) of
        ok -> ok;
        error -> {error, {erase_failed, Slot, Offset}};
        Other -> {error, {unexpected_erase, Other}}
    catch
        _:Reason -> {error, {erase_failed, Reason}}
    end.

%% Erase, then write: flash can only be written once between erases. Blocks
%% start on a sector boundary, and the tail is shorter than a sector.
write_sector(Slot, Offset, Data, Opts) ->
    case erase_sector(Slot, Offset, Opts) of
        ok -> partition_write(Slot, Offset, Data, Opts);
        {error, _} = Error -> Error
    end.

fetch(Slot, Parsed, Size, Checksum, Progress, Opts) ->
    State = #{
        slot => Slot,
        keys => maps:get(keys, Opts, []),
        opts => Opts,
        url => Parsed,
        offset => 0,
        written => 0,
        received => 0,
        resumes => 0,
        furthest => 0,
        stuck => 0,
        buffer => <<>>,
        hash => crypto:hash_init(sha256),
        size => Size,
        progress => Progress,
        reported => -1
    },
    finish(recv_loop(start_reader(State), State), Slot, Checksum, Opts).

%% == Resuming ==
%%
%% A connection can stop carrying data and never say so: over a cellular modem
%% the last bytes of a download sometimes never arrive, and AtomVM's
%% `ssl:recv/2' has no deadline. So the connection is read by a process of its
%% own, one batch at a time, and this one waits for each batch with a deadline,
%% `resume_after_ms' (10 s by default). On a connection that went quiet, failed
%% or closed short it reconnects and asks for the rest, `Range: bytes=N-',
%% telling `resumed' the byte it resumed from. It gives up once `resumes'
%% connections in a row (3 by default) brought no new byte: one that brought
%% any starts the count again, since a slow link can take several connections
%% to carry an archive. A new byte is one past the furthest any connection
%% reached: a server that ignores `Range' starts again from 0 each time, and
%% bytes it sends again are not progress, so a link that cuts every
%% connection at the same point still gives up. After one that brought nothing it waits before the
%% next, `resume_after_ms' times the count: a modem with no route for a few
%% seconds fails every connect at once, and would otherwise spend all of
%% `resumes' in a fraction of a second. The sha256 at the end still covers the
%% whole archive.
%% The reader is stopped before the next one connects: a board without PSRAM
%% may have room for one TLS session, not two.
-define(RESUME_AFTER_MS, 10000).
-define(RESUMES, 3).

recv_loop({Reader, _Monitor} = R, #{opts := Opts} = State) ->
    receive
        {?MODULE, Reader, {responses, Responses}} ->
            case handle(Responses, State) of
                %% A response can end short of the size: it was cut.
                {done, #{size := Size, received := Received} = Final} when Received < Size ->
                    resume(R, {error, {incomplete, Received}}, Final);
                {done, Final} ->
                    stop_reader(R),
                    flush(Final);
                {continue, Next} ->
                    %% The batch is written: free it before the next read
                    %% needs room beside it (see `write/2').
                    true = erlang:garbage_collect(),
                    Reader ! {?MODULE, self(), more},
                    recv_loop(R, Next);
                %% A server error may pass; another connection is worth it.
                {retry, Error} ->
                    resume(R, Error, State);
                {error, _} = Error ->
                    stop_reader(R),
                    Error
            end;
        %% Passive mode reports a peer close as an error even when the response
        %% was complete, which is how a body with no length ends. One that
        %% knows its length and is short of it was cut.
        {?MODULE, Reader, closed} ->
            case State of
                #{size := Size, received := Received} when Received < Size ->
                    resume(R, {error, {stream_failed, closed}}, State);
                _ ->
                    stop_reader(R),
                    flush(State)
            end;
        {?MODULE, Reader, {error, _} = Error} ->
            resume(R, Error, State)
    after maps:get(resume_after_ms, Opts, ?RESUME_AFTER_MS) ->
        resume(R, {error, download_stalled}, State)
    end.

%%-----------------------------------------------------------------------------
%% @doc The longest a download with these options goes without a word to its
%% owner while it is still within its budget of resumes.
%%
%% After a resume it waits `Stuck * resume_after_ms' before connecting again,
%% and a connection that then brings nothing takes `resume_after_ms' more to
%% give up on: at most `resumes * resume_after_ms' between two `resumed'. This
%% is that, and one deadline to spare. An owner that gives up on a quiet
%% download sooner cuts off one that would have carried on; `nh_agent' keeps
%% its `download_idle_ms' at least this long.
%% @end
%%-----------------------------------------------------------------------------
-spec quiet_limit(map()) -> pos_integer().
quiet_limit(Opts) ->
    (maps:get(resumes, Opts, ?RESUMES) + 1) * maps:get(resume_after_ms, Opts, ?RESUME_AFTER_MS).

%% Every byte arrived and only the end of the response did not: asking for
%% `bytes=Size-' would be answered 416, so it is done.
resume(R, _Error, #{size := Size, received := Received} = State) when Received >= Size ->
    stop_reader(R),
    flush(State);
resume(R, Error, State) ->
    #{opts := Opts, resumes := Resumes, received := Received, furthest := Furthest, stuck := Stuck} =
        State,
    stop_reader(R),
    Stuck1 =
        case Received > Furthest of
            true -> 0;
            false -> Stuck + 1
        end,
    case Stuck1 < maps:get(resumes, Opts, ?RESUMES) of
        true ->
            _ = (maps:get(resumed, Opts, fun(_Offset) -> ok end))(Received),
            _ = timer:sleep(Stuck1 * maps:get(resume_after_ms, Opts, ?RESUME_AFTER_MS)),
            Next = State#{
                resumes => Resumes + 1, furthest => max(Furthest, Received), stuck => Stuck1
            },
            recv_loop(start_reader(Next), Next);
        false ->
            Error
    end.

%% Linked, so it goes with the download if the agent stops that; monitored, so
%% the next one connects only once this one is gone.
start_reader(#{url := Url, received := Received, resumes := Resumes, opts := Opts}) ->
    Owner = self(),
    Headers =
        case Resumes of
            0 -> [];
            _ -> [{<<"Range">>, <<"bytes=", (integer_to_binary(Received))/binary, "-">>}]
        end,
    _ = (maps:get(started, Opts, fun() -> ok end))(),
    Reader = spawn_link(fun() -> reader(Owner, Url, Headers, http(Opts)) end),
    {Reader, monitor(process, Reader)}.

%% One that is waiting on a quiet connection hears nothing, so it is killed;
%% its socket goes with it.
stop_reader({Reader, Monitor}) ->
    unlink(Reader),
    exit(Reader, kill),
    receive
        {'DOWN', Monitor, process, Reader, _} -> ok
    end,
    receive
        {?MODULE, Reader, _} -> ok
    after 0 -> ok
    end.

reader(Owner, #{protocol := Protocol, host := Host, port := Port, path := Path}, Headers, Http) ->
    %% Passive because AtomVM's `ssl' asserts `{active, false}', and verified
    %% against the bundled CAs. A tampered archive is refused regardless:
    %% `finish/4' checks the sha256 NervesHub sent over the device socket.
    case Http:connect(Protocol, Host, Port, [{active, false}, {verify, verify_peer}]) of
        {ok, Conn} ->
            case Http:request(Conn, <<"GET">>, Path, Headers, undefined) of
                {ok, Conn2, _Ref} ->
                    read(Owner, Conn2, Http);
                {error, Reason} ->
                    _ = Http:close(Conn),
                    Owner ! {?MODULE, self(), {error, {request_failed, Reason}}}
            end;
        {error, Reason} ->
            Owner ! {?MODULE, self(), {error, {connect_failed, Reason}}}
    end.

%% A batch at a time: the next is read once the last is written, so a fast
%% link does not pile the archive up in a mailbox.
read(Owner, Conn, Http) ->
    case Http:recv(Conn, 0) of
        {ok, Conn2, Responses} ->
            Owner ! {?MODULE, self(), {responses, Responses}},
            %% What the read left behind (on a device, the record buffer it
            %% read into) is garbage now, and this process allocates too
            %% little for a collection to come on its own before the next read.
            true = erlang:garbage_collect(),
            receive
                {?MODULE, Owner, more} -> read(Owner, Conn2, Http)
            end;
        {error, {_Transport, closed}} ->
            Owner ! {?MODULE, self(), closed};
        {error, Reason} ->
            Owner ! {?MODULE, self(), {error, {stream_failed, Reason}}}
    end.

%% A resumed request answers 206 with the rest. 200 is all of it: a server that
%% ignores `Range' is allowed to, and the only thing to do is start again; each
%% sector is erased again as it is rewritten.
handle([], State) ->
    {continue, State};
handle([{status, _Ref, Status} | Rest], #{resumes := Resumes} = State) ->
    case {Status, Resumes} of
        {200, 0} ->
            handle(Rest, State);
        {206, N} when N > 0 ->
            handle(Rest, State);
        {200, _} ->
            handle(Rest, restart(State));
        _ when Status >= 500 ->
            {retry, {error, {http_status, Status}}};
        _ ->
            {error, {http_status, Status}}
    end;
handle([{header, _Ref, _Header} | Rest], State) ->
    handle(Rest, State);
handle([{trailer_header, _Ref, _Header} | Rest], State) ->
    handle(Rest, State);
handle([{data, _Ref, Chunk} | Rest], State) ->
    case write(Chunk, State) of
        {ok, Next} -> handle(Rest, Next);
        {error, _} = Error -> Error
    end;
handle([{done, _Ref} | _Rest], State) ->
    {done, State}.

restart(State) ->
    State#{
        offset => 0,
        written => 0,
        received => 0,
        buffer => <<>>,
        hash => crypto:hash_init(sha256)
    }.

%% Buffer to a block, write whole blocks, keep the remainder. The hash covers
%% the bytes as they arrive, so it catches corruption in flight rather than
%% re-reading what was just written.
%%
%% A read on a device is up to a 16 KB TLS record, and on a board without PSRAM
%% each one needs a contiguous block. So the chunk is never joined to the
%% buffer: whole blocks are written as windows on it, and what is kept for the
%% next read is a copy of the remainder, at most a block. A window would keep
%% the whole chunk alive until the next read, beside the next one.
write(Chunk, #{buffer := Buffer, hash := Hash, received := Received} = State) ->
    Next = State#{
        hash => crypto:hash_update(Hash, Chunk), received => Received + byte_size(Chunk)
    },
    case emit_blocks(Buffer, Chunk, Next) of
        {ok, Emitted} -> {ok, report(Emitted)};
        {error, _} = Error -> Error
    end.

emit_blocks(Buffer, Chunk, State) when byte_size(Buffer) + byte_size(Chunk) < ?BLOCK_SIZE ->
    {ok, State#{buffer => binary:copy(<<Buffer/binary, Chunk/binary>>)}};
emit_blocks(<<>>, Chunk, State) ->
    emit_whole(Chunk, State);
emit_blocks(Buffer, Chunk, State) ->
    Need = ?BLOCK_SIZE - byte_size(Buffer),
    <<Head:Need/binary, Rest/binary>> = Chunk,
    case emit_block(<<Buffer/binary, Head/binary>>, State) of
        {ok, Next} -> emit_whole(Rest, Next);
        {error, _} = Error -> Error
    end.

emit_whole(Chunk, State) when byte_size(Chunk) < ?BLOCK_SIZE ->
    {ok, State#{buffer => binary:copy(Chunk)}};
emit_whole(<<Block:?BLOCK_SIZE/binary, Rest/binary>>, State) ->
    case emit_block(Block, State) of
        {ok, Next} -> emit_whole(Rest, Next);
        {error, _} = Error -> Error
    end.

emit_block(Block, #{slot := Slot, offset := Offset, opts := Opts} = State) ->
    case write_sector(Slot, Offset, Block, Opts) of
        ok ->
            {ok, State#{
                offset => Offset + ?BLOCK_SIZE,
                written => maps:get(written, State) + ?BLOCK_SIZE
            }};
        {error, _} = Error ->
            Error
    end.

%% The tail, which will not be a whole block. Flash writes want a multiple of
%% four bytes, so it is padded; the archive's own length is what bounds it when
%% it is read back, not the partition's.
flush(#{buffer := Buffer, slot := Slot, offset := Offset, opts := Opts} = State) when
    byte_size(Buffer) > 0
->
    Padded = pad4(Buffer),
    case write_sector(Slot, Offset, Padded, Opts) of
        ok ->
            {ok, State#{
                buffer => <<>>,
                offset => Offset + byte_size(Padded),
                written => maps:get(written, State) + byte_size(Buffer)
            }};
        {error, _} = Error ->
            Error
    end;
flush(State) ->
    {ok, State}.

finish({ok, State}, Slot, Checksum, Opts) ->
    #{hash := Hash, written := Written, keys := Keys} = State,
    Digest = nh_metadata:hex(crypto:hash_final(Hash)),

    case digest_matches(Digest, Checksum) of
        true -> verify_and_arm(Slot, Written, Digest, Keys, Opts);
        false -> {error, {checksum_mismatch, Digest, Checksum}}
    end;
finish({error, _} = Error, _Slot, _Checksum, _Opts) ->
    Error.

%% Read it back before arming it. The digest proves what arrived over the wire;
%% this proves what actually landed in flash.
verify_and_arm(Slot, Written, Digest, Keys, Opts) ->
    case (flash(Opts)):read_metadata(Slot) of
        {ok, Metadata} ->
            case maps:get(avm_sha256, Metadata) of
                Digest -> check_signature(Slot, Metadata, Written, Keys, Opts);
                Other -> {error, {written_archive_mismatch, Other, Digest}}
            end;
        {error, Reason} ->
            {error, {unreadable_after_write, Reason}}
    end.

%% Configuring keys is what asks for signatures. A device with none has nothing
%% to check against and installs what NervesHub sent it; a device with keys
%% refuses anything they do not cover, including an archive carrying no
%% signature at all.
%%
%% This runs before the boot path moves, so a rejected archive sits in a slot
%% nothing boots from and the device keeps running what it had.
check_signature(Slot, Metadata, Written, [], Opts) ->
    arm(Slot, Metadata, Written, Opts);
check_signature(Slot, Metadata, Written, Keys, Opts) ->
    case (flash(Opts)):verify_signature(Slot, Keys) of
        {ok, _Key} ->
            arm(Slot, Metadata, Written, Opts);
        {error, verification_unavailable} ->
            %% Keys were configured, so signatures were asked for, and this VM
            %% cannot check them -- see `nh_signature:available/0'. Installing
            %% anyway would quietly drop the guarantee the keys were there to
            %% provide.
            {error, {signature_rejected, verification_unavailable}};
        {error, Reason} ->
            {error, {signature_rejected, Reason}}
    end.

%% The boot path moves last, and the trial markers are written before it: a
%% device that loses power between the two boots what it was already running,
%% while one that loses power after has the markers it needs to reverse the
%% move.
arm(Slot, _Metadata, _Written, Opts) ->
    Previous = (flash(Opts)):boot_partition(),

    with_ok(
        [
            fun() -> nvs_erase(?NVS_BOOT_ATTEMPTS, Opts) end,
            fun() -> nvs_put(?NVS_PREVIOUS, Previous, Opts) end,
            fun() -> nvs_put(?NVS_PENDING, Slot, Opts) end,
            fun() -> nvs_put_atomvm_boot_path(nh_slots:boot_path(Slot), Opts) end
        ],
        Slot
    ).

with_ok([], Result) ->
    {ok, Result};
with_ok([Step | Rest], Result) ->
    case Step() of
        ok -> with_ok(Rest, Result);
        {error, _} = Error -> Error
    end.

%%-----------------------------------------------------------------------------
%% @doc The slot a reboot is on trial for, if any.
%%
%% Set by an update and cleared by `commit/0'. A device that finds one here is
%% running firmware that has not yet proved itself.
%% @end
%%-----------------------------------------------------------------------------
-spec pending() -> {ok, binary()} | none.
pending() -> pending(#{}).

%%-----------------------------------------------------------------------------
%% @doc As `pending/0', against a given `esp' module.
%% @end
%%-----------------------------------------------------------------------------
-spec pending(map()) -> {ok, binary()} | none.
pending(Opts) ->
    case nvs_get(?NVS_PENDING, Opts) of
        undefined -> none;
        Slot -> {ok, Slot}
    end.

%%-----------------------------------------------------------------------------
%% @doc Accept the running firmware, so it is no longer on trial.
%%
%% Called once the device has done something that proves the update worked —
%% joining NervesHub is the evidence this library uses, because an update that
%% cannot reach the server is one nothing could recover from remotely.
%% @end
%%-----------------------------------------------------------------------------
-spec commit() -> ok | {error, term()}.
commit() -> commit(#{}).

%%-----------------------------------------------------------------------------
%% @doc As `commit/0', against a given `esp' module.
%% @end
%%-----------------------------------------------------------------------------
-spec commit(map()) -> ok | {error, term()}.
commit(Opts) ->
    Steps = [
        fun() -> nvs_erase(?NVS_PENDING, Opts) end,
        fun() -> nvs_erase(?NVS_PREVIOUS, Opts) end,
        fun() -> nvs_erase(?NVS_BOOT_ATTEMPTS, Opts) end,
        %% A firmware that proved itself is the end of whatever revert came
        %% before it, so the device stops reporting one.
        fun() -> nvs_erase(?NVS_REVERTED, Opts) end
    ],
    case with_ok(Steps, ok) of
        {ok, ok} -> ok;
        {error, _} = Error -> Error
    end.

%%-----------------------------------------------------------------------------
%% @doc Point the boot path back at the firmware that was running before.
%%
%% Does not reboot. The caller decides when, because reverting mid-flight and
%% rebooting immediately would cut off whatever it was trying to report.
%% @end
%%-----------------------------------------------------------------------------
-spec revert() -> {ok, binary()} | {error, term()}.
revert() -> revert(#{}).

%%-----------------------------------------------------------------------------
%% @doc As `revert/0', against a given `esp' module.
%% @end
%%-----------------------------------------------------------------------------
-spec revert(map()) -> {ok, binary()} | {error, term()}.
revert(Opts) ->
    case nvs_get(?NVS_PREVIOUS, Opts) of
        undefined ->
            {error, nothing_to_revert_to};
        Previous ->
            case nvs_put_atomvm_boot_path(nh_slots:boot_path(Previous), Opts) of
                ok ->
                    _ = commit(Opts),
                    %% Remembered past the reboot, so the firmware that comes
                    %% back up can tell NervesHub it is running because the
                    %% update did not work.
                    _ = nvs_put(?NVS_REVERTED, <<"1">>, Opts),
                    {ok, Previous};
                {error, _} = Error ->
                    Error
            end
    end.

%%-----------------------------------------------------------------------------
%% @doc Whether this device is running firmware it reverted to.
%%
%% True from a revert until the next update proves itself.
%% @end
%%-----------------------------------------------------------------------------
-spec reverted() -> boolean().
reverted() -> reverted(#{}).

-spec reverted(map()) -> boolean().
reverted(Opts) ->
    nvs_get(?NVS_REVERTED, Opts) =:= <<"1">>.

%%-----------------------------------------------------------------------------
%% @equiv begin_trial(MaxAttempts, #{})
%% @end
%%-----------------------------------------------------------------------------
-spec begin_trial(pos_integer()) -> none | {trial, binary(), pos_integer()} | {reverted, binary()}.
begin_trial(MaxAttempts) -> begin_trial(MaxAttempts, #{}).

%%-----------------------------------------------------------------------------
%% @doc Count this boot against firmware that is on trial.
%%
%% Called once per boot, before anything that could fail. A firmware on trial
%% gets `MaxAttempts' boots to reach NervesHub; one that has used them all is
%% reverted here, and the caller should restart the device into what it was
%% running before.
%%
%% Counting boots rather than trusting a timer is what catches the firmware
%% that crashes before any timer could fire: each crash is a boot, and the
%% count is in NVS where the crash cannot take it.
%%
%% Returns `none' for firmware that is not on trial, `{trial, Slot, Attempt}'
%% for one that has boots left, and `{reverted, Previous}' for one that had
%% none.
%% @end
%%-----------------------------------------------------------------------------
-spec begin_trial(pos_integer(), map()) ->
    none | {trial, binary(), pos_integer()} | {reverted, binary()}.
begin_trial(MaxAttempts, Opts) ->
    case pending(Opts) of
        none ->
            none;
        {ok, Slot} ->
            Attempt = boot_attempts(Opts) + 1,
            case Attempt > MaxAttempts of
                true ->
                    case revert(Opts) of
                        {ok, Previous} ->
                            {reverted, Previous};
                        {error, _} ->
                            %% Nothing to go back to. Carrying on is the only
                            %% option left, and counting further would not
                            %% change that.
                            {trial, Slot, Attempt}
                    end;
                false ->
                    _ = nvs_put(?NVS_BOOT_ATTEMPTS, integer_to_binary(Attempt), Opts),
                    {trial, Slot, Attempt}
            end
    end.

boot_attempts(Opts) ->
    case nvs_get(?NVS_BOOT_ATTEMPTS, Opts) of
        undefined ->
            0;
        Bin ->
            try binary_to_integer(Bin) of
                N when N >= 0 -> N;
                _ -> 0
            catch
                _:_ -> 0
            end
    end.

%%-----------------------------------------------------------------------------
%% @doc Run an update in its own process, reporting back to the caller.
%%
%% The download takes as long as it takes, and the agent has heartbeats to send
%% while it runs — so it does not run on the agent's process. The caller
%% receives `{nh_ota, self(), started}' each time a connection begins,
%% `{nh_ota, self(), {progress, Percent}}' as it goes,
%% `{nh_ota, self(), {resumed, Offset}}' for each resume (see `recv_loop/2'), and
%% `{nh_ota, self(), Result}' at the end.
%% @end
%%-----------------------------------------------------------------------------
-spec start_update(map(), pid()) -> pid().
start_update(Payload, Owner) ->
    start_update(Payload, Owner, #{}).

%%-----------------------------------------------------------------------------
%% @doc As `start_update/2', with options for `apply_update/2'.
%% @end
%%-----------------------------------------------------------------------------
-spec start_update(map(), pid(), map()) -> pid().
start_update(Payload, Owner, Opts) ->
    %% Monitored, not just spawned. A download that dies without sending a
    %% result would otherwise leave the agent waiting for one forever, and the
    %% platform seeing an update that started and never finished.
    {Pid, _Ref} =
        spawn_monitor(fun() ->
            Self = self(),
            Progress = fun(Percent) -> Owner ! {nh_ota, Self, {progress, Percent}} end,
            Started = fun() -> Owner ! {nh_ota, Self, started} end,
            Resumed = fun(Offset) -> Owner ! {nh_ota, Self, {resumed, Offset}} end,
            Owner !
                {nh_ota, Self,
                    apply_update(Payload, Opts#{
                        progress => Progress, started => Started, resumed => Resumed
                    })}
        end),

    Pid.

%%-----------------------------------------------------------------------------
%% @doc Compare a computed digest against the one NervesHub sent.
%%
%% Case insensitive: NervesHub stores a firmware checksum upper case and this
%% library works in lower case, and a comparison that failed on that alone
%% would reject every good download.
%% @end
%%-----------------------------------------------------------------------------
-spec digest_matches(binary(), binary() | undefined) -> boolean().
digest_matches(_Digest, undefined) -> false;
digest_matches(Digest, Checksum) when is_binary(Checksum) -> lower(Digest) =:= lower(Checksum);
digest_matches(_Digest, _Checksum) -> false.

lower(Bin) -> <<<<(lower_char(C))>> || <<C>> <= Bin>>.

lower_char(C) when C >= $A, C =< $Z -> C + 32;
lower_char(C) -> C.

%%-----------------------------------------------------------------------------
%% @doc Split a firmware URL into what `ahttp_client:connect/4' takes.
%%
%% Deliberately small: NervesHub hands out ordinary absolute URLs, and a full
%% URI parser is not something to carry onto a device for that.
%% @end
%%-----------------------------------------------------------------------------
-spec parse_url(binary() | string() | undefined) -> {ok, map()} | {error, term()}.
parse_url(undefined) ->
    {error, {missing_update_field, firmware_url}};
parse_url(Url) when is_list(Url) ->
    parse_url(list_to_binary(Url));
parse_url(<<"http://", Rest/binary>>) ->
    split_authority(http, 80, Rest);
parse_url(<<"https://", Rest/binary>>) ->
    split_authority(https, 443, Rest);
parse_url(Url) ->
    {error, {unsupported_url, Url}}.

split_authority(Protocol, DefaultPort, Rest) ->
    {Authority, Path} =
        case binary:match(Rest, <<"/">>) of
            {Pos, _} ->
                {binary:part(Rest, 0, Pos), binary:part(Rest, Pos, byte_size(Rest) - Pos)};
            nomatch ->
                {Rest, <<"/">>}
        end,

    case binary:split(Authority, <<":">>) of
        [Host] when byte_size(Host) > 0 ->
            {ok, #{protocol => Protocol, host => Host, port => DefaultPort, path => Path}};
        [Host, PortBin] when byte_size(Host) > 0 ->
            case port_number(PortBin) of
                {ok, Port} ->
                    {ok, #{protocol => Protocol, host => Host, port => Port, path => Path}};
                error ->
                    {error, {invalid_port, PortBin}}
            end;
        _ ->
            {error, {invalid_url_authority, Authority}}
    end.

port_number(Bin) ->
    try binary_to_integer(Bin) of
        Port when Port > 0, Port =< 65535 -> {ok, Port};
        _ -> error
    catch
        _:_ -> error
    end.

%% Percentages only, and only when one changes, so a large download does not
%% turn into hundreds of messages to the server.
report(#{size := Size, written := Written, reported := Reported, progress := Progress} = State) when
    is_integer(Size), Size > 0
->
    Percent = min(100, (Written * 100) div Size),
    case Percent > Reported of
        true ->
            _ = Progress(Percent),
            State#{reported => Percent};
        false ->
            State
    end;
report(State) ->
    State.

pad4(Bin) ->
    case byte_size(Bin) rem 4 of
        0 -> Bin;
        Rem -> <<Bin/binary, 0:((4 - Rem) * 8)>>
    end.

partition_write(Slot, Offset, Data, Opts) ->
    try apply(esp(Opts), partition_write, [Slot, Offset, Data]) of
        ok -> ok;
        error -> {error, {write_failed, Slot, Offset}};
        Other -> {error, {unexpected_write, Other}}
    catch
        _:Reason -> {error, {write_failed, Reason}}
    end.

nvs_put_atomvm_boot_path(Path, Opts) ->
    try apply(esp(Opts), nvs_set_binary, [atomvm, boot_path, Path]) of
        ok -> ok;
        Other -> {error, {boot_path_not_set, Other}}
    catch
        _:Reason -> {error, {boot_path_not_set, Reason}}
    end.

nvs_put(Key, Value, Opts) ->
    try apply(esp(Opts), nvs_set_binary, [?NVS_NAMESPACE, Key, Value]) of
        ok -> ok;
        Other -> {error, {nvs_write_failed, Key, Other}}
    catch
        _:Reason -> {error, {nvs_write_failed, Key, Reason}}
    end.

nvs_get(Key, Opts) ->
    try apply(esp(Opts), nvs_get_binary, [?NVS_NAMESPACE, Key]) of
        Value when is_binary(Value) -> Value;
        _ -> undefined
    catch
        _:_ -> undefined
    end.

%% `esp:nvs_erase_key/2' returns `ok' and does nothing when the key is not
%% there, so "already gone" needs no special case here. Anything else is a
%% failure worth reporting: swallowing it would let `commit/0' report a commit
%% that did not happen, leaving the pending marker on flash while the device
%% believes the firmware is validated.
nvs_erase(Key, Opts) ->
    try apply(esp(Opts), nvs_erase_key, [?NVS_NAMESPACE, Key]) of
        ok -> ok;
        Other -> {error, {nvs_erase_failed, Key, Other}}
    catch
        _:Reason -> {error, {nvs_erase_failed, Key, Reason}}
    end.
