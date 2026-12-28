%% A server that stops around a call, and a client that calls it.
-module(eta_call_down).
-behaviour(gen_server).

-include_lib("eta/include/eta.hrl").

-export([start/0, client/2]).
-export([init/1, handle_call/3, handle_cast/2]).

start() -> gen_server:start(?MODULE, [], []).

%% The call, then what the mailbox of the client holds.
client(Server, Request) ->
    Result =
        try
            gen_server:call(Server, Request, 100)
        catch
            exit:{Reason, _} -> {exit, Reason}
        end,
    timer:sleep(1000),
    {messages, Left} = process_info(self(), messages),
    {Result, Left}.

init([]) -> {ok, []}.

%% The server replies and stops before the client runs again.
handle_call(reply_and_stop, _From, S) ->
    {stop, normal, replied, S};
%% The server stops at the time of the call's time-out.
handle_call(stop_at_timeout, _From, S) ->
    timer:sleep(100),
    {stop, normal, S};
%% The server stops without a reply.
handle_call(stop, _From, S) ->
    {stop, normal, S}.

handle_cast(_Msg, S) -> {noreply, S}.
