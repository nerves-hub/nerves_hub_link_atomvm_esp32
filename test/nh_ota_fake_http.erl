%
% SPDX-License-Identifier: Apache-2.0 OR LGPL-2.1-or-later
%

%% @doc An `ahttp_client' that serves a binary from memory.
%%
%% `nh_ota' drives the download with `connect', `request' and then `recv', so
%% this hands back one batch of responses per call. The body is handed out in
%% chunks to exercise buffering across block boundaries, which is where a
%% streaming writer goes wrong.
%%
%% It can also misbehave the ways a real download does: drop the connection
%% part way (`drops'), or ignore a `Range' request and send everything again
%% (`ranges => false'). Every request's headers are kept, so a test can see
%% what was asked for.
%%
%% `serve_cut/2' cuts each connection in turn: `{At, stall}' stops handing out
%% data after byte `At' of the body and never answers again, `{At, close}'
%% closes there. A request with `Range: bytes=N-' gets 206 and the body from
%% `N'; `ranges/0' says what each request asked for.
%%
%% Each chunk is a binary of its own, as a socket read gives, not a window on
%% the body. `held/0' says the largest binary the downloading process kept, as
%% seen before each read: a buffer that is a window on a chunk keeps the whole
%% chunk alive.
-module(nh_ota_fake_http).

-export([serve/1, serve/2, serve_cut/2, fail_connect/0, ranges/0, stop/0, requests/0, held/0]).
-export([connect/4, request/5, recv/2, close/1]).

-define(NAME, ?MODULE).

%% @equiv serve(Body, 200)
serve(Body) -> serve(Body, 200).

%% `Opts' is a status code, or a map of:
%%   status  what to answer with, 200 by default
%%   ranges  whether to honour `Range', true by default
%%   drops   bytes after which each successive response is cut off, e.g.
%%           [5000] cuts the first response after 5000 bytes of body
%%   chunk   bytes per data response, 1500 by default
%%   owner   the process `held/0' looks at, the caller by default
serve(Body, Status) when is_integer(Status) ->
    serve(Body, #{status => Status});
serve(Body, Opts) when is_map(Opts) ->
    start(#{
        connect => ok,
        body => Body,
        status => maps:get(status, Opts, 200),
        honour_ranges => maps:get(ranges, Opts, true),
        cuts => [{drop, After} || After <- maps:get(drops, Opts, [])],
        chunk => maps:get(chunk, Opts, 1500),
        owner => maps:get(owner, Opts, self())
    }).

serve_cut(Body, Cuts) ->
    start(#{connect => ok, body => Body, status => 200, honour_ranges => true, cuts => Cuts}).

fail_connect() ->
    start(#{connect => fail, body => <<>>, status => 200, honour_ranges => true, cuts => []}).

ranges() -> call(ranges).

%% The headers of every request made, oldest first.
requests() -> call(requests).

%% Before each read, the size of the largest binary the `owner' held, oldest
%% first.
held() -> call(held).

start(State) ->
    stop(),
    Defaults = #{chunk => 1500, owner => self()},
    Initial = maps:merge(Defaults, State#{batches => [], ranges => [], requests => [], held => []}),
    register(?NAME, spawn(fun() -> loop(Initial) end)),
    ok.

stop() ->
    case whereis(?NAME) of
        undefined ->
            ok;
        Pid ->
            Pid ! stop,
            timer:sleep(1),
            ok
    end.

%% ----------------------------------------------- the `ahttp_client' interface

connect(_Protocol, _Host, _Port, _Opts) ->
    case call(connect) of
        ok -> {ok, conn};
        fail -> {error, refused}
    end.

request(Conn, _Method, _Path, Headers, _Body) ->
    ok = call({request, Headers}),
    {ok, Conn, ref}.

%% A spent body reports the peer close, which is what passive mode gives a
%% caller in place of active mode's `closed' response.
recv(_Conn, _Len) ->
    case call(next) of
        spent ->
            {error, {ssl, closed}};
        stall ->
            receive
            after infinity -> ok
            end;
        Responses ->
            {ok, conn, Responses}
    end.

close(_Conn) -> ok.

%% ------------------------------------------------------------------ internals

call(Message) ->
    ?NAME ! {self(), Message},
    receive
        {?NAME, Reply} -> Reply
    after 1000 -> error(fake_http_timeout)
    end.

loop(State) ->
    receive
        stop ->
            ok;
        {From, connect} ->
            From ! {?NAME, maps:get(connect, State)},
            loop(State);
        {From, ranges} ->
            From ! {?NAME, maps:get(ranges, State)},
            loop(State);
        {From, requests} ->
            From ! {?NAME, lists:reverse(maps:get(requests, State))},
            loop(State);
        {From, held} ->
            From ! {?NAME, lists:reverse(maps:get(held, State))},
            loop(State);
        {From, {request, Headers}} ->
            From ! {?NAME, ok},
            loop(respond(Headers, State));
        {From, next} ->
            case maps:get(batches, State) of
                [] ->
                    From ! {?NAME, spent},
                    loop(State);
                [stall | _] ->
                    From ! {?NAME, stall},
                    loop(State);
                [Batch | Rest] ->
                    %% Before the reply: once the batch is out it can be in the
                    %% owner's mailbox, which is not what it kept.
                    Held = [largest(State) | maps:get(held, State)],
                    From ! {?NAME, Batch},
                    loop(State#{batches => Rest, held => Held})
            end
    end.

%% The owner waits for this read, so what it holds now is what it carries
%% from one batch to the next.
largest(#{owner := Owner}) ->
    {binary, Binaries} = erlang:process_info(Owner, binary),
    lists:max([0 | [Size || {_Id, Size, _Refs} <- Binaries]]).

respond(Headers, #{body := Body, status := Status, cuts := Cuts, chunk := Chunk} = State) ->
    {Range, Start} = range(Headers),
    {Code, From} =
        case {Status, maps:get(honour_ranges, State), Start} of
            {200, true, N} when is_integer(N) -> {206, N};
            _ -> {Status, 0}
        end,
    {Cut, Later} =
        case Cuts of
            [] -> {none, []};
            [C | Cs] -> {C, Cs}
        end,
    State#{
        batches => batches(Body, Code, From, Cut, Chunk),
        cuts => Later,
        ranges => maps:get(ranges, State) ++ [Range],
        requests => [Headers | maps:get(requests, State)]
    }.

range(Headers) ->
    case lists:keyfind(<<"Range">>, 1, Headers) of
        {_, Value} ->
            Bin = iolist_to_binary(Value),
            <<"bytes=", Rest/binary>> = Bin,
            [N | _] = binary:split(Rest, <<"-">>),
            {Bin, binary_to_integer(N)};
        false ->
            {none, none}
    end.

%% One batch per `recv', 1500 bytes at a time by default, so a 4096 byte block boundary
%% falls mid-chunk. A drop counts from where this response starts; a cut, from
%% the start of the body.
batches(Body, Status, From, none, Size) ->
    batches(Body, Status, From, {byte_size(Body), done}, Size);
batches(Body, Status, From, {drop, After}, Size) ->
    End = min(From + After, byte_size(Body)),
    How =
        case End =:= byte_size(Body) of
            true -> done;
            false -> close
        end,
    batches(Body, Status, From, {End, How}, Size);
batches(Body, Status, From, {At, How}, Size) ->
    Part = binary:part(Body, From, At - From),
    head(Status) ++ [[{data, ref, Chunk}] || Chunk <- chunks(Part, Size)] ++ ending(How).

head(Status) ->
    [[{status, ref, Status}, {header, ref, {<<"content-type">>, <<"application/octet-stream">>}}]].

ending(done) -> [[{done, ref}]];
ending(stall) -> [stall];
ending(close) -> [].

chunks(<<>>, _Size) ->
    [];
chunks(Bin, Size) when byte_size(Bin) =< Size -> [binary:copy(Bin)];
chunks(Bin, Size) ->
    <<Chunk:Size/binary, Rest/binary>> = Bin,
    [binary:copy(Chunk) | chunks(Rest, Size)].
