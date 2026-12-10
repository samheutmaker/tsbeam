%%%-------------------------------------------------------------------
%%% @doc Node.js runtime & utility modules for tsbeam:
%%%   - string_decoder, readline, readline/promises, tty
%%%   - vm (with real in-process JS expression/statement evaluator)
%%%   - module, v8 (real heap stats + deep structured serialize/deserialize)
%%%   - test & test/reporters (real node:test runner + mocking)
%%%   - sqlite (real ETS-backed DatabaseSync SQL engine)
%%%   - punycode, constants, domain, inspector, sys, trace_events,
%%%     repl, wasi, sea, _http_common
%%% @end
%%%-------------------------------------------------------------------
-module(tsbeam_node_runtime_mods).

-export([
    string_decoder_exports/0,
    readline_exports/0,
    readline_promises_exports/0,
    tty_exports/0,
    vm_exports/0,
    module_exports/0,
    v8_exports/0,
    test_exports/0,
    test_reporters_exports/0,
    punycode_exports/0,
    constants_exports/0,
    domain_exports/0,
    inspector_exports/0,
    sys_exports/0,
    trace_events_exports/0,
    repl_exports/0,
    wasi_exports/0,
    sqlite_exports/0,
    sea_exports/0,
    http_common_exports/0,
    %% Internal helper exported for worker_threads {eval: true}
    eval_js/2
]).

-define(H, tsbeam_node_helpers).
-define(SYM_ITERATOR, {ts_sym, iterator, <<"Symbol.iterator">>}).
-define(SYM_ASYNC_ITERATOR, {ts_sym, async_iterator, <<"Symbol.asyncIterator">>}).

%%====================================================================
%% 1. string_decoder
%%====================================================================

string_decoder_exports() ->
    Cls = ?H:ctor(<<"StringDecoder">>, fun(This, Args) ->
        Enc = normalize_sd_enc(?H:arg(Args, 0)),
        LastChar = ?H:from_bytes(<<0, 0, 0, 0>>),
        ?H:set(This, <<"encoding">>, Enc),
        ?H:set(This, <<"lastChar">>, LastChar),
        ?H:set(This, <<"lastNeed">>, 0),
        ?H:set(This, <<"lastTotal">>, 0),
        ?H:obj_state_put(sd_state, This, #{
            enc => Enc,
            buf => <<>>,
            last_need => 0,
            last_total => 0
        }),
        This
    end, undefined),

    ?H:method(Cls, <<"write">>, fun(This, Args) ->
        St = require_sd_state(This),
        Input = ?H:arg(Args, 0),
        case sd_extract_input(Input, false) of
            {string, Str} -> Str;
            {bytes, <<>>} -> <<>>;
            {bytes, Chunk} ->
                Enc = maps:get(enc, St),
                check_sd_max_string_len(Chunk, Enc),
                {Out, St2} = sd_write(Chunk, St),
                update_sd_state(This, St2),
                Out
        end
    end),

    ?H:method(Cls, <<"end">>, fun(This, Args) ->
        St = require_sd_state(This),
        Input = ?H:arg(Args, 0),
        {WriteOut, St1} = case Input of
            undefined -> {<<>>, St};
            _ ->
                case sd_extract_input(Input, true) of
                    {string, Str} -> {Str, St};
                    {bytes, <<>>} -> {<<>>, St};
                    {bytes, Chunk} -> sd_write(Chunk, St)
                end
        end,
        EndOut = sd_end(St1),
        St2 = St1#{buf => <<>>, last_need => 0, last_total => 0},
        update_sd_state(This, St2),
        <<WriteOut/binary, EndOut/binary>>
    end),

    ?H:method(Cls, <<"text">>, fun(This, Args) ->
        St = require_sd_state(This),
        Input = ?H:arg(Args, 0),
        Offset = ?H:to_int(?H:arg(Args, 1, 0), 0),
        case sd_extract_input(Input, false) of
            {string, Str} -> Str;
            {bytes, Bytes} ->
                case Offset >= byte_size(Bytes) of
                    true -> <<>>;
                    false ->
                        Start = max(0, Offset),
                        Slice = binary:part(Bytes, Start, byte_size(Bytes) - Start),
                        Enc = maps:get(enc, St),
                        {Out, Rem, Need, Total} = sd_text_fresh(Slice, Enc),
                        update_sd_state(This, St#{buf => Rem, last_need => Need, last_total => Total}),
                        Out
                end
        end
    end),

    ?H:make_module([
        {<<"StringDecoder">>, Cls}
    ]).

require_sd_state(This) ->
    case ?H:obj_state_get(sd_state, This) of
        St when is_map(St) -> St;
        _ ->
            Err = ?H:make_error(<<"TypeError">>, <<"The \"this\" argument must be an instance of StringDecoder">>),
            ?H:set(Err, <<"code">>, <<"ERR_INVALID_THIS">>),
            tsbeam_rt:throw_js(Err)
    end.

update_sd_state(This, #{buf := Buf, last_need := Need, last_total := Total} = St) ->
    ?H:obj_state_put(sd_state, This, St),
    PadLen = max(0, 4 - byte_size(Buf)),
    Padded = case byte_size(Buf) >= 4 of
        true -> binary:part(Buf, 0, 4);
        false -> <<Buf/binary, 0:(PadLen * 8)>>
    end,
    ?H:set(This, <<"lastChar">>, ?H:from_bytes(Padded)),
    ?H:set(This, <<"lastNeed">>, Need),
    ?H:set(This, <<"lastTotal">>, Total),
    ok.

normalize_sd_enc(undefined) ->
    <<"utf8">>;
normalize_sd_enc(Val) when is_binary(Val) ->
    case string:lowercase(Val) of
        <<"utf-8">> -> <<"utf8">>;
        <<"utf8">> -> <<"utf8">>;
        <<"utf-16le">> -> <<"utf16le">>;
        <<"utf16le">> -> <<"utf16le">>;
        <<"ucs2">> -> <<"utf16le">>;
        <<"ucs-2">> -> <<"utf16le">>;
        <<"base64">> -> <<"base64">>;
        <<"base64url">> -> <<"base64url">>;
        <<"latin1">> -> <<"latin1">>;
        <<"binary">> -> <<"latin1">>;
        <<"ascii">> -> <<"ascii">>;
        <<"hex">> -> <<"hex">>;
        _ -> throw_unknown_encoding(Val)
    end;
normalize_sd_enc(Val) ->
    throw_unknown_encoding(Val).

throw_unknown_encoding(Val) ->
    ValBin = ?H:to_bin(Val),
    Err = ?H:make_error(<<"TypeError">>, <<"Unknown encoding: ", ValBin/binary>>),
    ?H:set(Err, <<"code">>, <<"ERR_UNKNOWN_ENCODING">>),
    tsbeam_rt:throw_js(Err).

sd_extract_input(Val, _AllowUndef) when is_binary(Val) ->
    {string, Val};
sd_extract_input({ts_typed_arr, _} = TA, _AllowUndef) ->
    {bytes, tsbeam_node_buffer:get_bytes(TA)};
sd_extract_input({ts_buf, Ref} = Buf, _AllowUndef) ->
    case tsbeam_js:get_heap(Ref) of
        #{kind := K} when K =:= array_buffer; K =:= shared_array_buffer ->
            throw_invalid_buf_arg(Buf);
        _ ->
            {bytes, tsbeam_node_buffer:get_bytes(Buf)}
    end;
sd_extract_input({ts_obj, _} = Obj, _AllowUndef) ->
    case ?H:get(Obj, <<"buffer">>) of
        {ts_buf, _} ->
            {bytes, tsbeam_node_buffer:get_bytes(Obj)};
        _ ->
            throw_invalid_buf_arg(Obj)
    end;
sd_extract_input(Val, _AllowUndef) ->
    throw_invalid_buf_arg(Val).

throw_invalid_buf_arg(Val) ->
    Rec = case Val of
        null -> <<"null">>;
        undefined -> <<"undefined">>;
        _ -> <<"type ", (tsbeam_js:typeof(Val))/binary>>
    end,
    Msg = <<"The \"buf\" argument must be an instance of Buffer, TypedArray, or DataView. Received ", Rec/binary>>,
    Err = ?H:make_error(<<"TypeError">>, Msg),
    ?H:set(Err, <<"code">>, <<"ERR_INVALID_ARG_TYPE">>),
    tsbeam_rt:throw_js(Err).

check_sd_max_string_len(Chunk, Enc) ->
    MaxLen = 16#1fffffe8,
    TooLong = case Enc of
        <<"utf16le">> -> (byte_size(Chunk) div 2) > MaxLen;
        <<"hex">> -> (byte_size(Chunk) * 2) > MaxLen;
        <<"base64">> -> ((byte_size(Chunk) * 4) div 3) > MaxLen;
        <<"base64url">> -> ((byte_size(Chunk) * 4) div 3) > MaxLen;
        _ -> byte_size(Chunk) > MaxLen
    end,
    case TooLong of
        true ->
            Err = ?H:make_error(<<"Error">>, <<"Cannot create a string longer than 0x1fffffe8 characters">>),
            ?H:set(Err, <<"code">>, <<"ERR_STRING_TOO_LONG">>),
            tsbeam_rt:throw_js(Err);
        false ->
            ok
    end.

sd_write(Chunk, #{enc := <<"utf8">>, buf := Pending, last_need := Need, last_total := Total} = St) ->
    {Prefix, RestChunk, St1} = case Need > 0 of
        true ->
            case utf8_fill_last(Pending, Need, Total, Chunk) of
                {incomplete, NewPending, NewNeed} ->
                    {<<>>, <<>>, St#{buf => NewPending, last_need => NewNeed, last_total => Total}};
                {done, CompletedBytes, RemChunk} ->
                    {whatwg_utf8_decode(CompletedBytes), RemChunk, St#{buf => <<>>, last_need => 0, last_total => 0}}
            end;
        false ->
            {<<>>, Chunk, St}
    end,
    case RestChunk of
        <<>> ->
            {Prefix, St1};
        _ ->
            {MainOut, NewRem, NewNeed2, NewTotal2} = sd_text_fresh(RestChunk, <<"utf8">>),
            {<<Prefix/binary, MainOut/binary>>, St1#{buf => NewRem, last_need => NewNeed2, last_total => NewTotal2}}
    end;
sd_write(Chunk, #{enc := <<"utf16le">>, buf := Pending, last_need := Need, last_total := Total} = St) ->
    {Prefix, RestChunk, St1} = case Need > 0 of
        true ->
            Take = min(Need, byte_size(Chunk)),
            <<Head:Take/binary, Tail/binary>> = Chunk,
            NewPending = <<Pending/binary, Head/binary>>,
            RemNeed = Need - Take,
            case RemNeed > 0 of
                true ->
                    {<<>>, <<>>, St#{buf => NewPending, last_need => RemNeed, last_total => Total}};
                false ->
                    case Total =:= 2 andalso is_utf16le_high_surrogate(NewPending) of
                        true ->
                            %% Completed first 2 bytes of a surrogate pair; need 2 more!
                            case byte_size(Tail) of
                                0 ->
                                    {<<>>, <<>>, St#{buf => NewPending, last_need => 2, last_total => 4}};
                                1 ->
                                    {<<>>, <<>>, St#{buf => <<NewPending/binary, Tail/binary>>, last_need => 1, last_total => 4}};
                                _ ->
                                    <<Lo:2/binary, Tail2/binary>> = Tail,
                                    {utf16le_to_wtf8(<<NewPending/binary, Lo/binary>>), Tail2,
                                     St#{buf => <<>>, last_need => 0, last_total => 0}}
                            end;
                        false ->
                            {utf16le_to_wtf8(NewPending), Tail, St#{buf => <<>>, last_need => 0, last_total => 0}}
                    end
            end;
        false ->
            {<<>>, Chunk, St}
    end,
    case RestChunk of
        <<>> ->
            {Prefix, St1};
        _ ->
            {MainOut, NewRem, NewNeed2, NewTotal2} = sd_text_fresh(RestChunk, <<"utf16le">>),
            {<<Prefix/binary, MainOut/binary>>, St1#{buf => NewRem, last_need => NewNeed2, last_total => NewTotal2}}
    end;
sd_write(Chunk, #{enc := Enc, buf := Pending} = St) when Enc =:= <<"base64">>; Enc =:= <<"base64url">> ->
    Combined = <<Pending/binary, Chunk/binary>>,
    {Out, Rem, Need, Total} = sd_text_fresh(Combined, Enc),
    {Out, St#{buf => Rem, last_need => Need, last_total => Total}};
sd_write(Chunk, #{enc := Enc} = St) ->
    {?H:decode_bytes(Chunk, Enc), St#{buf => <<>>, last_need => 0, last_total => 0}}.

sd_text_fresh(<<>>, _Enc) ->
    {<<>>, <<>>, 0, 0};
sd_text_fresh(Bin, <<"utf8">>) ->
    {Main, Rem, Need, Total} = utf8_split_incomplete(Bin),
    {whatwg_utf8_decode(Main), Rem, Need, Total};
sd_text_fresh(Bin, <<"utf16le">>) ->
    Len = byte_size(Bin),
    case Len rem 2 of
        1 ->
            EvenLen = Len - 1,
            <<Even:EvenLen/binary, Last:1/binary>> = Bin,
            {utf16le_to_wtf8(Even), Last, 1, 2};
        0 ->
            Last2 = binary:part(Bin, Len - 2, 2),
            case is_utf16le_high_surrogate(Last2) of
                true ->
                    PrefLen = Len - 2,
                    <<Pref:PrefLen/binary, Surr:2/binary>> = Bin,
                    {utf16le_to_wtf8(Pref), Surr, 2, 4};
                false ->
                    {utf16le_to_wtf8(Bin), <<>>, 0, 0}
            end
    end;
sd_text_fresh(Bin, <<"base64">>) ->
    Len = (byte_size(Bin) div 3) * 3,
    <<Main:Len/binary, Rem/binary>> = Bin,
    {Need, Total} = case byte_size(Rem) of
        0 -> {0, 0};
        N -> {3 - N, 3}
    end,
    {base64:encode(Main), Rem, Need, Total};
sd_text_fresh(Bin, <<"base64url">>) ->
    Len = (byte_size(Bin) div 3) * 3,
    <<Main:Len/binary, Rem/binary>> = Bin,
    {Need, Total} = case byte_size(Rem) of
        0 -> {0, 0};
        N -> {3 - N, 3}
    end,
    {?H:decode_bytes(Main, <<"base64url">>), Rem, Need, Total};
sd_text_fresh(Bin, Enc) ->
    {?H:decode_bytes(Bin, Enc), <<>>, 0, 0}.

sd_end(#{buf := <<>>}) ->
    <<>>;
sd_end(#{enc := <<"utf8">>, buf := Pending}) ->
    whatwg_utf8_decode(Pending);
sd_end(#{enc := <<"utf16le">>, buf := Pending}) ->
    EvenLen = (byte_size(Pending) div 2) * 2,
    <<Even:EvenLen/binary, _/binary>> = Pending,
    utf16le_to_wtf8(Even);
sd_end(#{enc := Enc, buf := Pending}) ->
    ?H:decode_bytes(Pending, Enc).

utf8_check_byte(B) when B =< 16#7F -> 0;
utf8_check_byte(B) when (B bsr 5) =:= 2#110 -> 2;
utf8_check_byte(B) when (B bsr 4) =:= 2#1110 -> 3;
utf8_check_byte(B) when (B bsr 3) =:= 2#11110 -> 4;
utf8_check_byte(_) -> 0.

utf8_fill_last(Pending, 0, _Total, Rest) ->
    {done, Pending, Rest};
utf8_fill_last(Pending, Need, _Total, <<>>) ->
    {incomplete, Pending, Need};
utf8_fill_last(Pending, Need, Total, <<B, Rest/binary>>) when (B band 16#C0) =:= 16#80 ->
    utf8_fill_last(<<Pending/binary, B>>, Need - 1, Total, Rest);
utf8_fill_last(Pending, _Need, _Total, Rest) ->
    %% Non-continuation byte terminates incomplete buffered sequence early
    {done, Pending, Rest}.

utf8_split_incomplete(Bin) ->
    Len = byte_size(Bin),
    B1 = binary:at(Bin, Len - 1),
    case utf8_check_byte(B1) of
        C1 when C1 > 0 ->
            {binary:part(Bin, 0, Len - 1), <<B1>>, C1 - 1, C1};
        0 when (B1 band 16#C0) =:= 16#80, Len >= 2 ->
            B2 = binary:at(Bin, Len - 2),
            case utf8_check_byte(B2) of
                C2 when C2 >= 3 ->
                    {binary:part(Bin, 0, Len - 2), <<B2, B1>>, C2 - 2, C2};
                0 when (B2 band 16#C0) =:= 16#80, Len >= 3 ->
                    B3 = binary:at(Bin, Len - 3),
                    case utf8_check_byte(B3) of
                        4 ->
                            {binary:part(Bin, 0, Len - 3), <<B3, B2, B1>>, 1, 4};
                        _ ->
                            {Bin, <<>>, 0, 0}
                    end;
                _ ->
                    {Bin, <<>>, 0, 0}
            end;
        _ ->
            {Bin, <<>>, 0, 0}
    end.

whatwg_utf8_decode(<<>>) -> <<>>;
whatwg_utf8_decode(Bin) ->
    case unicode:characters_to_binary(Bin, utf8, utf8) of
        Valid when is_binary(Valid) -> Valid;
        _ -> whatwg_utf8_loop(Bin, [])
    end.

whatwg_utf8_loop(<<>>, Acc) ->
    iolist_to_binary(lists:reverse(Acc));
whatwg_utf8_loop(<<B, Rest/binary>>, Acc) when B =< 16#7F ->
    whatwg_utf8_loop(Rest, [<<B>> | Acc]);
whatwg_utf8_loop(<<B1, B2, Rest/binary>>, Acc)
  when B1 >= 16#C2, B1 =< 16#DF, B2 >= 16#80, B2 =< 16#BF ->
    whatwg_utf8_loop(Rest, [<<B1, B2>> | Acc]);
whatwg_utf8_loop(<<16#E0, B2, B3, Rest/binary>>, Acc)
  when B2 >= 16#A0, B2 =< 16#BF, B3 >= 16#80, B3 =< 16#BF ->
    whatwg_utf8_loop(Rest, [<<16#E0, B2, B3>> | Acc]);
whatwg_utf8_loop(<<B1, B2, B3, Rest/binary>>, Acc)
  when ((B1 >= 16#E1 andalso B1 =< 16#EC) orelse B1 =:= 16#EE orelse B1 =:= 16#EF),
       B2 >= 16#80, B2 =< 16#BF, B3 >= 16#80, B3 =< 16#BF ->
    whatwg_utf8_loop(Rest, [<<B1, B2, B3>> | Acc]);
whatwg_utf8_loop(<<16#ED, B2, B3, Rest/binary>>, Acc)
  when B2 >= 16#80, B2 =< 16#9F, B3 >= 16#80, B3 =< 16#BF ->
    whatwg_utf8_loop(Rest, [<<16#ED, B2, B3>> | Acc]);
whatwg_utf8_loop(<<16#F0, B2, B3, B4, Rest/binary>>, Acc)
  when B2 >= 16#90, B2 =< 16#BF, B3 >= 16#80, B3 =< 16#BF, B4 >= 16#80, B4 =< 16#BF ->
    whatwg_utf8_loop(Rest, [<<16#F0, B2, B3, B4>> | Acc]);
whatwg_utf8_loop(<<B1, B2, B3, B4, Rest/binary>>, Acc)
  when B1 >= 16#F1, B1 =< 16#F3, B2 >= 16#80, B2 =< 16#BF, B3 >= 16#80, B3 =< 16#BF, B4 >= 16#80, B4 =< 16#BF ->
    whatwg_utf8_loop(Rest, [<<B1, B2, B3, B4>> | Acc]);
whatwg_utf8_loop(<<16#F4, B2, B3, B4, Rest/binary>>, Acc)
  when B2 >= 16#80, B2 =< 16#8F, B3 >= 16#80, B3 =< 16#BF, B4 >= 16#80, B4 =< 16#BF ->
    whatwg_utf8_loop(Rest, [<<16#F4, B2, B3, B4>> | Acc]);
%% Maximal subparts of ill-formed 4-byte (3 valid bytes)
whatwg_utf8_loop(<<16#F0, B2, B3, Rest/binary>>, Acc)
  when B2 >= 16#90, B2 =< 16#BF, B3 >= 16#80, B3 =< 16#BF ->
    whatwg_utf8_loop(Rest, [<<16#EF, 16#BF, 16#BD>> | Acc]);
whatwg_utf8_loop(<<B1, B2, B3, Rest/binary>>, Acc)
  when B1 >= 16#F1, B1 =< 16#F3, B2 >= 16#80, B2 =< 16#BF, B3 >= 16#80, B3 =< 16#BF ->
    whatwg_utf8_loop(Rest, [<<16#EF, 16#BF, 16#BD>> | Acc]);
whatwg_utf8_loop(<<16#F4, B2, B3, Rest/binary>>, Acc)
  when B2 >= 16#80, B2 =< 16#8F, B3 >= 16#80, B3 =< 16#BF ->
    whatwg_utf8_loop(Rest, [<<16#EF, 16#BF, 16#BD>> | Acc]);
%% Maximal subparts of ill-formed 3-byte / 4-byte (2 valid bytes)
whatwg_utf8_loop(<<16#E0, B2, Rest/binary>>, Acc)
  when B2 >= 16#A0, B2 =< 16#BF ->
    whatwg_utf8_loop(Rest, [<<16#EF, 16#BF, 16#BD>> | Acc]);
whatwg_utf8_loop(<<B1, B2, Rest/binary>>, Acc)
  when ((B1 >= 16#E1 andalso B1 =< 16#EC) orelse B1 =:= 16#EE orelse B1 =:= 16#EF),
       B2 >= 16#80, B2 =< 16#BF ->
    whatwg_utf8_loop(Rest, [<<16#EF, 16#BF, 16#BD>> | Acc]);
whatwg_utf8_loop(<<16#ED, B2, Rest/binary>>, Acc)
  when B2 >= 16#80, B2 =< 16#9F ->
    whatwg_utf8_loop(Rest, [<<16#EF, 16#BF, 16#BD>> | Acc]);
whatwg_utf8_loop(<<16#F0, B2, Rest/binary>>, Acc)
  when B2 >= 16#90, B2 =< 16#BF ->
    whatwg_utf8_loop(Rest, [<<16#EF, 16#BF, 16#BD>> | Acc]);
whatwg_utf8_loop(<<B1, B2, Rest/binary>>, Acc)
  when B1 >= 16#F1, B1 =< 16#F3, B2 >= 16#80, B2 =< 16#BF ->
    whatwg_utf8_loop(Rest, [<<16#EF, 16#BF, 16#BD>> | Acc]);
whatwg_utf8_loop(<<16#F4, B2, Rest/binary>>, Acc)
  when B2 >= 16#80, B2 =< 16#8F ->
    whatwg_utf8_loop(Rest, [<<16#EF, 16#BF, 16#BD>> | Acc]);
%% Any other invalid single byte
whatwg_utf8_loop(<<_, Rest/binary>>, Acc) ->
    whatwg_utf8_loop(Rest, [<<16#EF, 16#BF, 16#BD>> | Acc]).

is_utf16le_high_surrogate(<<Lo:8, Hi:8>>) ->
    Code = (Hi bsl 8) bor Lo,
    Code >= 16#D800 andalso Code =< 16#DBFF;
is_utf16le_high_surrogate(_) ->
    false.

utf16le_to_wtf8(<<>>) -> <<>>;
utf16le_to_wtf8(Bin) ->
    case unicode:characters_to_binary(Bin, {utf16, little}, utf8) of
        Valid when is_binary(Valid) -> Valid;
        _ -> utf16le_to_wtf8_loop(Bin, [])
    end.

utf16le_to_wtf8_loop(<<>>, Acc) ->
    iolist_to_binary(lists:reverse(Acc));
utf16le_to_wtf8_loop(<<Hi:16/little, Lo:16/little, Rest/binary>>, Acc)
  when Hi >= 16#D800, Hi =< 16#DBFF, Lo >= 16#DC00, Lo =< 16#DFFF ->
    CP = 16#10000 + ((Hi - 16#D800) bsl 10) + (Lo - 16#DC00),
    utf16le_to_wtf8_loop(Rest, [<<CP/utf8>> | Acc]);
utf16le_to_wtf8_loop(<<U:16/little, Rest/binary>>, Acc)
  when U >= 16#D800, U =< 16#DFFF ->
    W = <<16#ED, (16#A0 + ((U - 16#D800) bsr 6)), (16#80 + (U band 16#3F))>>,
    utf16le_to_wtf8_loop(Rest, [W | Acc]);
utf16le_to_wtf8_loop(<<U:16/little, Rest/binary>>, Acc) ->
    utf16le_to_wtf8_loop(Rest, [<<U/utf8>> | Acc]);
utf16le_to_wtf8_loop(_, Acc) ->
    iolist_to_binary(lists:reverse(Acc)).

%%====================================================================
%% 2. readline & readline/promises
%%====================================================================

readline_exports() ->
    IfaceCtor = make_rl_interface_ctor(false),
    ?H:make_module([
        {<<"Interface">>, IfaceCtor},
        {<<"createInterface">>, ?H:fn(fun(_, Args) -> ?H:construct(IfaceCtor, Args) end, <<"createInterface">>, 1)},
        {<<"clearLine">>, ?H:fn(fun rl_clear_line/2, <<"clearLine">>, 3)},
        {<<"clearScreenDown">>, ?H:fn(fun rl_clear_screen_down/2, <<"clearScreenDown">>, 2)},
        {<<"cursorTo">>, ?H:fn(fun rl_cursor_to/2, <<"cursorTo">>, 4)},
        {<<"moveCursor">>, ?H:fn(fun rl_move_cursor/2, <<"moveCursor">>, 4)},
        {<<"emitKeypressEvents">>, ?H:fn(fun(_, _) -> undefined end, <<"emitKeypressEvents">>, 2)},
        {<<"promises">>, readline_promises_exports()}
    ]).

readline_promises_exports() ->
    IfaceCtor = make_rl_interface_ctor(true),
    ?H:make_module([
        {<<"Interface">>, IfaceCtor},
        {<<"createInterface">>, ?H:fn(fun(_, Args) -> ?H:construct(IfaceCtor, Args) end, <<"createInterface">>, 1)}
    ]).

make_rl_interface_ctor(IsPromises) ->
    Cls = ?H:ctor(<<"Interface">>, fun(This, Args) ->
        tsbeam_node_events:attach_emitter_methods(This),
        {Input, Output, Prompt} = case Args of
            [{ts_obj, _} = Opts] ->
                case ?H:is_callable(?H:get(Opts, <<"on">>)) of
                    true -> {Opts, undefined, <<"> ">>};
                    false ->
                        {?H:get(Opts, <<"input">>),
                         ?H:get(Opts, <<"output">>),
                         ?H:to_bin(?H:get(Opts, <<"prompt">>, <<"> ">>))}
                end;
            [In, Out | _] -> {In, Out, <<"> ">>};
            _ -> {undefined, undefined, <<"> ">>}
        end,
        ?H:obj_state_put(rl_state, This, #{
            input => Input,
            output => Output,
            prompt => Prompt,
            buffer => <<>>,
            closed => false,
            paused => false,
            question_cb => undefined,
            lines => [],
            waiters => []
        }),
        %% Hook into input stream if it supports 'on'
        case ?H:is_nullish(Input) of
            false ->
                case ?H:is_callable(?H:get(Input, <<"on">>)) of
                    true ->
                        DataCb = ?H:fn(fun(_, A) ->
                            rl_feed_data(This, ?H:to_bytes(?H:arg(A, 0, <<>>))),
                            undefined
                        end, <<"onData">>, 1),
                        EndCb = ?H:fn(fun(_, _) ->
                            rl_close_impl(This),
                            undefined
                        end, <<"onEnd">>, 0),
                        ?H:call_method(Input, <<"on">>, [<<"data">>, DataCb]),
                        ?H:call_method(Input, <<"on">>, [<<"end">>, EndCb]);
                    false -> ok
                end;
            true -> ok
        end,
        This
    end, undefined),

    ?H:method(Cls, <<"write">>, fun(This, Args) ->
        Data = ?H:arg(Args, 0),
        case ?H:is_nullish(Data) of
            true -> ok;
            false -> rl_feed_data(This, ?H:to_bytes(Data))
        end,
        undefined
    end),

    ?H:method(Cls, <<"question">>, fun(This, Args) ->
        Query = ?H:to_bin(?H:arg(Args, 0, <<>>)),
        St = ?H:obj_state_get(rl_state, This),
        rl_write_output(maps:get(output, St), Query),
        case IsPromises of
            true ->
                {Prom, Resolve, _Reject} = ?H:make_deferred(),
                Cb = ?H:fn(fun(_, A) -> Resolve(?H:arg(A, 0, <<>>)), undefined end, <<"qRes">>, 1),
                rl_set_question(This, Cb),
                Prom;
            false ->
                Cb = case length(Args) >= 3 of
                    true -> ?H:arg(Args, 2);
                    false -> ?H:arg(Args, 1)
                end,
                rl_set_question(This, Cb),
                undefined
        end
    end),

    ?H:method(Cls, <<"close">>, fun(This, _) ->
        rl_close_impl(This),
        undefined
    end),

    ?H:method(Cls, <<"pause">>, fun(This, _) ->
        St = ?H:obj_state_get(rl_state, This),
        ?H:obj_state_put(rl_state, This, St#{paused => true}),
        tsbeam_node_events:emit(This, <<"pause">>, []),
        This
    end),

    ?H:method(Cls, <<"resume">>, fun(This, _) ->
        St = ?H:obj_state_get(rl_state, This),
        ?H:obj_state_put(rl_state, This, St#{paused => false}),
        tsbeam_node_events:emit(This, <<"resume">>, []),
        This
    end),

    ?H:method(Cls, <<"setPrompt">>, fun(This, Args) ->
        P = ?H:to_bin(?H:arg(Args, 0, <<>>)),
        St = ?H:obj_state_get(rl_state, This),
        ?H:obj_state_put(rl_state, This, St#{prompt => P}),
        undefined
    end),

    ?H:method(Cls, <<"getPrompt">>, fun(This, _) ->
        maps:get(prompt, ?H:obj_state_get(rl_state, This), <<"> ">>)
    end),

    ?H:method(Cls, <<"prompt">>, fun(This, _) ->
        St = ?H:obj_state_get(rl_state, This),
        rl_write_output(maps:get(output, St), maps:get(prompt, St)),
        undefined
    end),

    ?H:method(Cls, ?SYM_ASYNC_ITERATOR, fun(This, _) ->
        Iter = ?H:new_obj(),
        NextFn = ?H:fn(fun(_, _) ->
            St = ?H:obj_state_get(rl_state, This),
            case maps:get(lines, St) of
                [Line | Rest] ->
                    ?H:obj_state_put(rl_state, This, St#{lines => Rest}),
                    ?H:resolved_promise(?H:new_obj([{<<"value">>, Line}, {<<"done">>, false}]));
                [] ->
                    case maps:get(closed, St) of
                        true ->
                            ?H:resolved_promise(?H:new_obj([{<<"value">>, undefined}, {<<"done">>, true}]));
                        false ->
                            {Prom, Resolve, _Reject} = ?H:make_deferred(),
                            Waiters = maps:get(waiters, St) ++ [Resolve],
                            ?H:obj_state_put(rl_state, This, St#{waiters => Waiters}),
                            Prom
                    end
            end
        end, <<"next">>, 0),
        ?H:set(Iter, <<"next">>, NextFn),
        ?H:set(Iter, ?SYM_ASYNC_ITERATOR, ?H:fn(fun(Self, _) -> Self end, <<"[Symbol.asyncIterator]">>, 0)),
        Iter
    end),

    Cls.

rl_set_question(This, Cb) ->
    St = ?H:obj_state_get(rl_state, This),
    case maps:get(lines, St) of
        [Line | Rest] ->
            ?H:obj_state_put(rl_state, This, St#{lines => Rest}),
            case ?H:is_callable(Cb) of
                true -> ?H:call(Cb, This, [Line]);
                false -> ok
            end;
        [] ->
            ?H:obj_state_put(rl_state, This, St#{question_cb => Cb})
    end.

rl_feed_data(This, Chunk) ->
    St = ?H:obj_state_get(rl_state, This),
    case maps:get(closed, St, false) of
        true -> ok;
        false ->
            Buf = <<(maps:get(buffer, St))/binary, Chunk/binary>>,
            {Lines, Rem} = split_lines(Buf),
            ?H:obj_state_put(rl_state, This, St#{buffer => Rem}),
            lists:foreach(fun(Line) -> rl_deliver_line(This, Line) end, Lines)
    end.

rl_deliver_line(This, Line) ->
    St = ?H:obj_state_get(rl_state, This),
    case maps:get(question_cb, St) of
        Cb when Cb =/= undefined ->
            ?H:obj_state_put(rl_state, This, St#{question_cb => undefined}),
            case ?H:is_callable(Cb) of
                true -> ?H:call(Cb, This, [Line]);
                false -> ok
            end;
        undefined ->
            case maps:get(waiters, St) of
                [W | RestW] ->
                    ?H:obj_state_put(rl_state, This, St#{waiters => RestW}),
                    W(?H:new_obj([{<<"value">>, Line}, {<<"done">>, false}]));
                [] ->
                    ?H:obj_state_put(rl_state, This, St#{lines => maps:get(lines, St) ++ [Line]})
            end,
            tsbeam_node_events:emit(This, <<"line">>, [Line])
    end.

rl_close_impl(This) ->
    St = ?H:obj_state_get(rl_state, This),
    case maps:get(closed, St, false) of
        true -> ok;
        false ->
            Rem = maps:get(buffer, St),
            ?H:obj_state_put(rl_state, This, St#{buffer => <<>>}),
            case Rem of
                <<>> -> ok;
                _ -> rl_deliver_line(This, Rem)
            end,
            St2 = ?H:obj_state_get(rl_state, This),
            Waiters = maps:get(waiters, St2),
            ?H:obj_state_put(rl_state, This, St2#{closed => true, waiters => []}),
            lists:foreach(fun(W) ->
                W(?H:new_obj([{<<"value">>, undefined}, {<<"done">>, true}]))
            end, Waiters),
            tsbeam_node_events:emit(This, <<"close">>, [])
    end.

split_lines(Bin) ->
    Parts = binary:split(Bin, <<"\n">>, [global]),
    case Parts of
        [Only] -> {[], Only};
        _ ->
            {Head, [Last]} = lists:split(length(Parts) - 1, Parts),
            Cleaned = [strip_cr(L) || L <- Head],
            {Cleaned, Last}
    end.

strip_cr(Bin) ->
    Size = byte_size(Bin),
    case Size > 0 andalso binary:at(Bin, Size - 1) =:= $\r of
        true -> binary:part(Bin, 0, Size - 1);
        false -> Bin
    end.

rl_write_output(undefined, _Data) -> ok;
rl_write_output(null, _Data) -> ok;
rl_write_output(Out, Data) ->
    case ?H:is_callable(?H:get(Out, <<"write">>)) of
        true -> ?H:call_method(Out, <<"write">>, [Data]);
        false -> ok
    end.

rl_clear_line(_This, Args) ->
    Stream = ?H:arg(Args, 0),
    Dir = ?H:to_int(?H:arg(Args, 1, 0), 0),
    Cb = ?H:arg(Args, 2),
    Seq = case Dir of
        D when D < 0 -> <<27, "[1K">>;
        D when D > 0 -> <<27, "[0K">>;
        _ -> <<27, "[2K">>
    end,
    rl_write_output(Stream, Seq),
    case ?H:is_callable(Cb) of true -> ?H:call(Cb, undefined, []); false -> ok end,
    true.

rl_clear_screen_down(_This, Args) ->
    Stream = ?H:arg(Args, 0),
    Cb = ?H:arg(Args, 1),
    rl_write_output(Stream, <<27, "[0J">>),
    case ?H:is_callable(Cb) of true -> ?H:call(Cb, undefined, []); false -> ok end,
    true.

rl_cursor_to(_This, Args) ->
    Stream = ?H:arg(Args, 0),
    X = ?H:to_int(?H:arg(Args, 1, 0), 0),
    Y = ?H:arg(Args, 2),
    Cb = case ?H:is_callable(Y) of true -> Y; false -> ?H:arg(Args, 3) end,
    Seq = case is_integer(Y) of
        true -> <<27, $[, (integer_to_binary(Y + 1))/binary, $;, (integer_to_binary(X + 1))/binary, $H>>;
        false -> <<27, $[, (integer_to_binary(X + 1))/binary, $G>>
    end,
    rl_write_output(Stream, Seq),
    case ?H:is_callable(Cb) of true -> ?H:call(Cb, undefined, []); false -> ok end,
    true.

rl_move_cursor(_This, Args) ->
    Stream = ?H:arg(Args, 0),
    DX = ?H:to_int(?H:arg(Args, 1, 0), 0),
    DY = ?H:to_int(?H:arg(Args, 2, 0), 0),
    Cb = ?H:arg(Args, 3),
    SX = if DX < 0 -> <<27, $[, (integer_to_binary(-DX))/binary, $D>>;
            DX > 0 -> <<27, $[, (integer_to_binary(DX))/binary, $C>>;
            true -> <<>> end,
    SY = if DY < 0 -> <<27, $[, (integer_to_binary(-DY))/binary, $A>>;
            DY > 0 -> <<27, $[, (integer_to_binary(DY))/binary, $B>>;
            true -> <<>> end,
    rl_write_output(Stream, <<SX/binary, SY/binary>>),
    case ?H:is_callable(Cb) of true -> ?H:call(Cb, undefined, []); false -> ok end,
    true.

%%====================================================================
%% 3. tty
%%====================================================================

tty_exports() ->
    ReadCtor = ?H:ctor(<<"ReadStream">>, fun(This, Args) ->
        tsbeam_node_events:attach_emitter_methods(This),
        Fd = ?H:to_int(?H:arg(Args, 0, 0), 0),
        ?H:set(This, <<"fd">>, Fd),
        ?H:set(This, <<"isTTY">>, is_fd_tty(Fd)),
        ?H:set(This, <<"isRaw">>, false),
        This
    end, undefined),
    ?H:method(ReadCtor, <<"setRawMode">>, fun(This, Args) ->
        ?H:set(This, <<"isRaw">>, ?H:to_bool(?H:arg(Args, 0, false))),
        This
    end),

    WriteCtor = ?H:ctor(<<"WriteStream">>, fun(This, Args) ->
        tsbeam_node_events:attach_emitter_methods(This),
        Fd = ?H:to_int(?H:arg(Args, 0, 1), 1),
        ?H:set(This, <<"fd">>, Fd),
        ?H:set(This, <<"isTTY">>, is_fd_tty(Fd)),
        {Cols, Rows} = tty_dimensions(),
        ?H:set(This, <<"columns">>, Cols),
        ?H:set(This, <<"rows">>, Rows),
        This
    end, undefined),
    ?H:method(WriteCtor, <<"getWindowSize">>, fun(This, _) ->
        ?H:list_to_arr([?H:get(This, <<"columns">>, 80), ?H:get(This, <<"rows">>, 24)])
    end),
    ?H:method(WriteCtor, <<"getColorDepth">>, fun(_, _) -> 8 end),
    ?H:method(WriteCtor, <<"hasColors">>, fun(_, _) -> true end),
    ?H:method(WriteCtor, <<"write">>, fun(This, Args) ->
        Data = ?H:to_bin(?H:arg(Args, 0, <<>>)),
        case ?H:get(This, <<"fd">>, 1) of
            2 -> io:put_chars(standard_error, Data);
            _ -> io:put_chars(standard_io, Data)
        end,
        true
    end),

    ?H:make_module([
        {<<"isatty">>, ?H:fn(fun(_, Args) -> is_fd_tty(?H:arg(Args, 0)) end, <<"isatty">>, 1)},
        {<<"ReadStream">>, ReadCtor},
        {<<"WriteStream">>, WriteCtor}
    ]).

is_fd_tty(Fd) when is_integer(Fd), Fd >= 0, Fd =< 2 ->
    case io:columns() of
        {ok, _} -> true;
        _ -> false
    end;
is_fd_tty(_) ->
    false.

tty_dimensions() ->
    Cols = case io:columns() of {ok, C} -> C; _ -> 80 end,
    Rows = case io:rows() of {ok, R} -> R; _ -> 24 end,
    {Cols, Rows}.

%%====================================================================
%% 4. vm (Real JS Expression/Statement Evaluator)
%%====================================================================

vm_exports() ->
    ScriptCtor = ?H:ctor(<<"Script">>, fun(This, Args) ->
        Code = ?H:to_bin(?H:arg(Args, 0, <<>>)),
        ?H:obj_state_put(vm_code, This, Code),
        This
    end, undefined),

    ?H:method(ScriptCtor, <<"runInThisContext">>, fun(This, _Args) ->
        Code = ?H:obj_state_get(vm_code, This, <<>>),
        eval_js(Code, tsbeam_rt:global_this())
    end),
    ?H:method(ScriptCtor, <<"runInContext">>, fun(This, Args) ->
        Code = ?H:obj_state_get(vm_code, This, <<>>),
        Ctx = ?H:arg(Args, 0, ?H:new_obj()),
        eval_js(Code, Ctx)
    end),
    ?H:method(ScriptCtor, <<"runInNewContext">>, fun(This, Args) ->
        Code = ?H:obj_state_get(vm_code, This, <<>>),
        Ctx = case ?H:arg(Args, 0) of
            undefined -> ?H:new_obj();
            S -> S
        end,
        ?H:obj_state_put(vm_is_ctx, Ctx, true),
        eval_js(Code, Ctx)
    end),

    ?H:make_module([
        {<<"Script">>, ScriptCtor},
        {<<"createContext">>, ?H:fn(fun(_, Args) ->
            Obj = case ?H:arg(Args, 0) of
                undefined -> ?H:new_obj();
                O -> O
            end,
            ?H:obj_state_put(vm_is_ctx, Obj, true),
            Obj
        end, <<"createContext">>, 1)},
        {<<"isContext">>, ?H:fn(fun(_, Args) ->
            ?H:obj_state_get(vm_is_ctx, ?H:arg(Args, 0), false) =:= true
        end, <<"isContext">>, 1)},
        {<<"runInNewContext">>, ?H:fn(fun(_, Args) ->
            Code = ?H:to_bin(?H:arg(Args, 0, <<>>)),
            Sandbox = case ?H:arg(Args, 1) of
                undefined -> ?H:new_obj();
                S -> S
            end,
            ?H:obj_state_put(vm_is_ctx, Sandbox, true),
            eval_js(Code, Sandbox)
        end, <<"runInNewContext">>, 2)},
        {<<"runInThisContext">>, ?H:fn(fun(_, Args) ->
            Code = ?H:to_bin(?H:arg(Args, 0, <<>>)),
            eval_js(Code, tsbeam_rt:global_this())
        end, <<"runInThisContext">>, 1)},
        {<<"runInContext">>, ?H:fn(fun(_, Args) ->
            Code = ?H:to_bin(?H:arg(Args, 0, <<>>)),
            Ctx = ?H:arg(Args, 1, ?H:new_obj()),
            eval_js(Code, Ctx)
        end, <<"runInContext">>, 2)}
    ]).

%%--------------------------------------------------------------------
%% Mini JS Lexer, Parser & Evaluator (for vm & worker_threads eval)
%%--------------------------------------------------------------------

eval_js(CodeBin, Sandbox) when is_binary(CodeBin) ->
    Tokens = js_tokenize(CodeBin),
    {Stmts, _Rest} = js_parse_program(Tokens),
    Env = #{sandbox => Sandbox, this => Sandbox, locals => #{}},
    {Val, _Env2} = js_eval_stmts(Stmts, Env, undefined),
    Val.

js_tokenize(Bin) ->
    js_tok(Bin, []).

js_tok(<<>>, Acc) -> lists:reverse([eof | Acc]);
js_tok(<<C, Rest/binary>>, Acc) when C =:= $\s; C =:= $\t; C =:= $\n; C =:= $\r ->
    js_tok(Rest, Acc);
js_tok(<<"//", Rest/binary>>, Acc) ->
    js_tok(skip_line_comment(Rest), Acc);
js_tok(<<"/*", Rest/binary>>, Acc) ->
    js_tok(skip_block_comment(Rest), Acc);
js_tok(<<$', Rest/binary>>, Acc) ->
    {Str, Tail} = read_js_str(Rest, $', <<>>),
    js_tok(Tail, [{str, Str} | Acc]);
js_tok(<<$", Rest/binary>>, Acc) ->
    {Str, Tail} = read_js_str(Rest, $", <<>>),
    js_tok(Tail, [{str, Str} | Acc]);
js_tok(<<$`, Rest/binary>>, Acc) ->
    {Str, Tail} = read_js_str(Rest, $`, <<>>),
    js_tok(Tail, [{str, Str} | Acc]);
js_tok(<<"===", Rest/binary>>, Acc) -> js_tok(Rest, [{op, <<"===">>} | Acc]);
js_tok(<<"!==", Rest/binary>>, Acc) -> js_tok(Rest, [{op, <<"!==">>} | Acc]);
js_tok(<<"==", Rest/binary>>, Acc) -> js_tok(Rest, [{op, <<"==">>} | Acc]);
js_tok(<<"!=", Rest/binary>>, Acc) -> js_tok(Rest, [{op, <<"!=">>} | Acc]);
js_tok(<<"<=", Rest/binary>>, Acc) -> js_tok(Rest, [{op, <<"<=">>} | Acc]);
js_tok(<<">=", Rest/binary>>, Acc) -> js_tok(Rest, [{op, <<">=">>} | Acc]);
js_tok(<<"&&", Rest/binary>>, Acc) -> js_tok(Rest, [{op, <<"&&">>} | Acc]);
js_tok(<<"||", Rest/binary>>, Acc) -> js_tok(Rest, [{op, <<"||">>} | Acc]);
js_tok(<<"??", Rest/binary>>, Acc) -> js_tok(Rest, [{op, <<"??">>} | Acc]);
js_tok(<<"**", Rest/binary>>, Acc) -> js_tok(Rest, [{op, <<"**">>} | Acc]);
js_tok(<<"=>", Rest/binary>>, Acc) -> js_tok(Rest, [{op, <<"=>">>} | Acc]);
js_tok(<<"+=", Rest/binary>>, Acc) -> js_tok(Rest, [{op, <<"+=">>} | Acc]);
js_tok(<<"-=", Rest/binary>>, Acc) -> js_tok(Rest, [{op, <<"-=">>} | Acc]);
js_tok(<<"*=", Rest/binary>>, Acc) -> js_tok(Rest, [{op, <<"*=">>} | Acc]);
js_tok(<<"/=", Rest/binary>>, Acc) -> js_tok(Rest, [{op, <<"/=">>} | Acc]);
js_tok(<<"++", Rest/binary>>, Acc) -> js_tok(Rest, [{op, <<"++">>} | Acc]);
js_tok(<<"--", Rest/binary>>, Acc) -> js_tok(Rest, [{op, <<"--">>} | Acc]);
js_tok(<<C, Rest/binary>>, Acc) when C >= $0, C =< $9 ->
    {Num, Tail} = read_js_num(<<C, Rest/binary>>),
    js_tok(Tail, [{num, Num} | Acc]);
js_tok(<<C, Rest/binary>>, Acc) when
    (C >= $a andalso C =< $z); (C >= $A andalso C =< $Z); C =:= $_; C =:= $$ ->
    {Id, Tail} = read_js_ident(Rest, <<C>>),
    Tok = case Id of
        <<"true">> -> {bool, true};
        <<"false">> -> {bool, false};
        <<"null">> -> null;
        <<"undefined">> -> undefined;
        <<"var">> -> {kw, var};
        <<"let">> -> {kw, 'let'};
        <<"const">> -> {kw, const};
        <<"return">> -> {kw, return};
        <<"if">> -> {kw, 'if'};
        <<"else">> -> {kw, 'else'};
        <<"while">> -> {kw, while};
        <<"for">> -> {kw, for};
        <<"function">> -> {kw, function};
        <<"new">> -> {kw, new};
        <<"typeof">> -> {kw, typeof};
        <<"delete">> -> {kw, delete};
        <<"await">> -> {kw, await};
        <<"this">> -> {kw, this};
        <<"throw">> -> {kw, throw};
        <<"try">> -> {kw, 'try'};
        <<"catch">> -> {kw, 'catch'};
        _ -> {id, Id}
    end,
    js_tok(Tail, [Tok | Acc]);
js_tok(<<C, Rest/binary>>, Acc) ->
    js_tok(Rest, [{punc, <<C>>} | Acc]).

skip_line_comment(<<>>) -> <<>>;
skip_line_comment(<<$\n, Rest/binary>>) -> Rest;
skip_line_comment(<<_, Rest/binary>>) -> skip_line_comment(Rest).

skip_block_comment(<<>>) -> <<>>;
skip_block_comment(<<"*/", Rest/binary>>) -> Rest;
skip_block_comment(<<_, Rest/binary>>) -> skip_block_comment(Rest).

read_js_str(<<>>, _Quote, Acc) -> {Acc, <<>>};
read_js_str(<<Quote, Rest/binary>>, Quote, Acc) -> {Acc, Rest};
read_js_str(<<$\\, $n, Rest/binary>>, Q, Acc) -> read_js_str(Rest, Q, <<Acc/binary, $\n>>);
read_js_str(<<$\\, $r, Rest/binary>>, Q, Acc) -> read_js_str(Rest, Q, <<Acc/binary, $\r>>);
read_js_str(<<$\\, $t, Rest/binary>>, Q, Acc) -> read_js_str(Rest, Q, <<Acc/binary, $\t>>);
read_js_str(<<$\\, C, Rest/binary>>, Q, Acc) -> read_js_str(Rest, Q, <<Acc/binary, C>>);
read_js_str(<<C, Rest/binary>>, Q, Acc) -> read_js_str(Rest, Q, <<Acc/binary, C>>).

read_js_num(<<"0x", Rest/binary>>) ->
    {Hex, Tail} = take_while_bin(Rest, fun(C) ->
        (C >= $0 andalso C =< $9) orelse (C >= $a andalso C =< $f) orelse (C >= $A andalso C =< $F)
    end),
    {binary_to_integer(Hex, 16), Tail};
read_js_num(Bin) ->
    {IntPart, Rest1} = take_while_bin(Bin, fun(C) -> C >= $0 andalso C =< $9 end),
    case Rest1 of
        <<$., C, Tail1/binary>> when C >= $0, C =< $9 ->
            {FracPart, Tail2} = take_while_bin(<<C, Tail1/binary>>, fun(X) -> X >= $0 andalso X =< $9 end),
            {binary_to_float(<<IntPart/binary, ".", FracPart/binary>>), Tail2};
        _ ->
            {binary_to_integer(IntPart), Rest1}
    end.

read_js_ident(<<C, Rest/binary>>, Acc) when
    (C >= $a andalso C =< $z); (C >= $A andalso C =< $Z);
    (C >= $0 andalso C =< $9); C =:= $_; C =:= $$ ->
    read_js_ident(Rest, <<Acc/binary, C>>);
read_js_ident(Rest, Acc) ->
    {Acc, Rest}.

take_while_bin(Bin, Pred) ->
    take_while_bin(Bin, Pred, <<>>).

take_while_bin(<<C, Rest/binary>>, Pred, Acc) ->
    case Pred(C) of
        true -> take_while_bin(Rest, Pred, <<Acc/binary, C>>);
        false -> {Acc, <<C, Rest/binary>>}
    end;
take_while_bin(<<>>, _Pred, Acc) ->
    {Acc, <<>>}.

js_parse_program(Toks) ->
    js_parse_stmts(Toks, []).

js_parse_stmts([eof | _] = T, Acc) -> {lists:reverse(Acc), T};
js_parse_stmts([{punc, <<"}">>} | _] = T, Acc) -> {lists:reverse(Acc), T};
js_parse_stmts([{punc, <<";">>} | Rest], Acc) -> js_parse_stmts(Rest, Acc);
js_parse_stmts(Toks, Acc) ->
    {Stmt, Rest} = js_parse_stmt(Toks),
    Rest2 = case Rest of
        [{punc, <<";">>} | T] -> T;
        _ -> Rest
    end,
    js_parse_stmts(Rest2, [Stmt | Acc]).

js_parse_stmt([{kw, Kind} | Rest]) when Kind =:= var; Kind =:= 'let'; Kind =:= const ->
    case Rest of
        [{punc, <<"{">>} | Rest1] ->
            {Bindings, Rest2} = parse_obj_destructure(Rest1, []),
            [{punc, <<"=">>} | Rest3] = Rest2,
            {InitExpr, Rest4} = js_parse_expr(Rest3),
            {{decl_obj, Kind, Bindings, InitExpr}, Rest4};
        [{id, Name}, {punc, <<"=">>} | Rest1] ->
            {InitExpr, Rest2} = js_parse_expr(Rest1),
            {{decl, Kind, Name, InitExpr}, Rest2};
        [{id, Name} | Rest1] ->
            {{decl, Kind, Name, {lit, undefined}}, Rest1}
    end;
js_parse_stmt([{kw, return} | Rest]) ->
    case Rest of
        [{punc, <<";">>} | _] -> {{return, {lit, undefined}}, Rest};
        [{punc, <<"}">>} | _] -> {{return, {lit, undefined}}, Rest};
        [eof | _] -> {{return, {lit, undefined}}, Rest};
        _ ->
            {Expr, Rest2} = js_parse_expr(Rest),
            {{return, Expr}, Rest2}
    end;
js_parse_stmt([{kw, throw} | Rest]) ->
    {Expr, Rest2} = js_parse_expr(Rest),
    {{throw_stmt, Expr}, Rest2};
js_parse_stmt([{kw, 'if'}, {punc, <<"(">>} | Rest]) ->
    {Cond, [{punc, <<")">>} | Rest1]} = js_parse_expr(Rest),
    {ThenS, Rest2} = js_parse_stmt(Rest1),
    case Rest2 of
        [{kw, 'else'} | Rest3] ->
            {ElseS, Rest4} = js_parse_stmt(Rest3),
            {{if_stmt, Cond, ThenS, ElseS}, Rest4};
        _ ->
            {{if_stmt, Cond, ThenS, undefined}, Rest2}
    end;
js_parse_stmt([{kw, while}, {punc, <<"(">>} | Rest]) ->
    {Cond, [{punc, <<")">>} | Rest1]} = js_parse_expr(Rest),
    {Body, Rest2} = js_parse_stmt(Rest1),
    {{while_stmt, Cond, Body}, Rest2};
js_parse_stmt([{kw, for}, {punc, <<"(">>} | Rest]) ->
    {Init, Rest1} = case Rest of
        [{punc, <<";">>} | T0] -> {undefined, T0};
        _ ->
            {I, [{punc, <<";">>} | T1]} = js_parse_stmt(Rest),
            {I, T1}
    end,
    {Cond, Rest2} = case Rest1 of
        [{punc, <<";">>} | T2] -> {{lit, true}, T2};
        _ ->
            {C, [{punc, <<";">>} | T3]} = js_parse_expr(Rest1),
            {C, T3}
    end,
    {Update, Rest3} = case Rest2 of
        [{punc, <<")">>} | T4] -> {undefined, T4};
        _ ->
            {U, [{punc, <<")">>} | T5]} = js_parse_expr(Rest2),
            {U, T5}
    end,
    {Body, Rest4} = js_parse_stmt(Rest3),
    {{for_stmt, Init, Cond, Update, Body}, Rest4};
js_parse_stmt([{kw, 'try'} | Rest]) ->
    {TryBlock, Rest1} = js_parse_stmt(Rest),
    case Rest1 of
        [{kw, 'catch'}, {punc, <<"(">>}, {id, ErrVar}, {punc, <<")">>} | Rest2] ->
            {CatchBlock, Rest3} = js_parse_stmt(Rest2),
            {{try_catch, TryBlock, ErrVar, CatchBlock}, Rest3};
        [{kw, 'catch'} | Rest2] ->
            {CatchBlock, Rest3} = js_parse_stmt(Rest2),
            {{try_catch, TryBlock, undefined, CatchBlock}, Rest3};
        _ ->
            {TryBlock, Rest1}
    end;
js_parse_stmt([{id, <<"async">>}, {kw, function}, {id, Name}, {punc, <<"(">>} | Rest]) ->
    {Params, Rest1} = parse_param_list(Rest, []),
    {Body, Rest2} = js_parse_stmt(Rest1),
    {{async_fn_decl, Name, Params, Body}, Rest2};
js_parse_stmt([{kw, function}, {id, Name}, {punc, <<"(">>} | Rest]) ->
    {Params, Rest1} = parse_param_list(Rest, []),
    {Body, Rest2} = js_parse_stmt(Rest1),
    {{fn_decl, Name, Params, Body}, Rest2};
js_parse_stmt([{punc, <<"{">>} | Rest]) ->
    {Stmts, [{punc, <<"}">>} | Rest1]} = js_parse_stmts(Rest, []),
    {{block, Stmts}, Rest1};
js_parse_stmt(Toks) ->
    {Expr, Rest} = js_parse_expr(Toks),
    {{expr_stmt, Expr}, Rest}.

parse_obj_destructure([{punc, <<"}">>} | Rest], Acc) ->
    {lists:reverse(Acc), Rest};
parse_obj_destructure([{id, Key}, {punc, <<":">>}, {id, Alias} | Rest], Acc) ->
    Rest2 = case Rest of [{punc, <<",">>} | T] -> T; _ -> Rest end,
    parse_obj_destructure(Rest2, [{Key, Alias} | Acc]);
parse_obj_destructure([{id, Key} | Rest], Acc) ->
    Rest2 = case Rest of [{punc, <<",">>} | T] -> T; _ -> Rest end,
    parse_obj_destructure(Rest2, [{Key, Key} | Acc]).

parse_param_list([{punc, <<")">>} | Rest], Acc) ->
    {lists:reverse(Acc), Rest};
parse_param_list([{id, P} | Rest], Acc) ->
    Rest2 = case Rest of [{punc, <<",">>} | T] -> T; _ -> Rest end,
    parse_param_list(Rest2, [P | Acc]).

js_parse_expr(Toks) ->
    js_parse_assign(Toks).

js_parse_assign(Toks) ->
    %% Check arrow function: (a, b) => ... or x => ...
    case try_parse_arrow(Toks) of
        {ok, ArrowAst, Rest} -> {ArrowAst, Rest};
        no ->
            {Left, Rest} = js_parse_ternary(Toks),
            case Rest of
                [{punc, <<"=">>} | Tail] ->
                    {Right, Rest2} = js_parse_assign(Tail),
                    {{assign, <<"=">>, Left, Right}, Rest2};
                [{op, Op} | Tail] when Op =:= <<"+=">>; Op =:= <<"-=">>; Op =:= <<"*=">>; Op =:= <<"/=">> ->
                    {Right, Rest2} = js_parse_assign(Tail),
                    {{assign, Op, Left, Right}, Rest2};
                _ ->
                    {Left, Rest}
            end
    end.

try_parse_arrow([{id, <<"async">>}, {id, P}, {op, <<"=>">>} | Rest]) ->
    parse_arrow_body([P], Rest, true);
try_parse_arrow([{id, <<"async">>}, {punc, <<"(">>} | Rest]) ->
    case parse_arrow_params(Rest, []) of
        {ok, Params, [{op, <<"=>">>} | Tail]} ->
            parse_arrow_body(Params, Tail, true);
        _ -> no
    end;
try_parse_arrow([{id, P}, {op, <<"=>">>} | Rest]) ->
    parse_arrow_body([P], Rest, false);
try_parse_arrow([{punc, <<"(">>} | Rest]) ->
    case parse_arrow_params(Rest, []) of
        {ok, Params, [{op, <<"=>">>} | Tail]} ->
            parse_arrow_body(Params, Tail, false);
        _ -> no
    end;
try_parse_arrow(_) -> no.

parse_arrow_params([{punc, <<")">>} | Rest], Acc) ->
    {ok, lists:reverse(Acc), Rest};
parse_arrow_params([{id, P}, {punc, <<",">>} | Rest], Acc) ->
    parse_arrow_params(Rest, [P | Acc]);
parse_arrow_params([{id, P}, {punc, <<")">>} | Rest], Acc) ->
    {ok, lists:reverse([P | Acc]), Rest};
parse_arrow_params(_, _) -> no.

parse_arrow_body(Params, [{punc, <<"{">>} | _] = Toks, IsAsync) ->
    {Block, Rest} = js_parse_stmt(Toks),
    Tag = case IsAsync of true -> async_arrow_expr; false -> arrow_expr end,
    {ok, {Tag, Params, Block}, Rest};
parse_arrow_body(Params, Toks, IsAsync) ->
    {Expr, Rest} = js_parse_assign(Toks),
    Tag = case IsAsync of true -> async_arrow_expr; false -> arrow_expr end,
    {ok, {Tag, Params, {return, Expr}}, Rest}.

js_parse_ternary(Toks) ->
    {Cond, Rest} = js_parse_nullish(Toks),
    case Rest of
        [{punc, <<"?">>} | T1] ->
            {ThenE, [{punc, <<":">>} | T2]} = js_parse_assign(T1),
            {ElseE, T3} = js_parse_assign(T2),
            {{ternary, Cond, ThenE, ElseE}, T3};
        _ -> {Cond, Rest}
    end.

js_parse_nullish(Toks) -> js_parse_binop(Toks, fun js_parse_or/1, [<<"??">>]).
js_parse_or(Toks) -> js_parse_binop(Toks, fun js_parse_and/1, [<<"||">>]).
js_parse_and(Toks) -> js_parse_binop(Toks, fun js_parse_eq/1, [<<"&&">>]).
js_parse_eq(Toks) -> js_parse_binop(Toks, fun js_parse_rel/1, [<<"===">>, <<"!==">>, <<"==">>, <<"!=">>]).
js_parse_rel(Toks) -> js_parse_binop(Toks, fun js_parse_add/1, [<<"<">>, <<">">>, <<"<=">>, <<">=">>]).
js_parse_add(Toks) -> js_parse_binop(Toks, fun js_parse_mul/1, [<<"+">>, <<"-">>]).
js_parse_mul(Toks) -> js_parse_binop(Toks, fun js_parse_pow/1, [<<"*">>, <<"/">>, <<"%">>]).
js_parse_pow(Toks) -> js_parse_binop(Toks, fun js_parse_unary/1, [<<"**">>]).

js_parse_binop(Toks, SubFn, Ops) ->
    {Left, Rest} = SubFn(Toks),
    js_parse_binop_loop(Left, Rest, SubFn, Ops).

js_parse_binop_loop(Left, [{TokType, Op} | Tail] = Rest, SubFn, Ops) when TokType =:= op; TokType =:= punc ->
    case lists:member(Op, Ops) of
        true ->
            {Right, Rest2} = SubFn(Tail),
            js_parse_binop_loop({binop, Op, Left, Right}, Rest2, SubFn, Ops);
        false ->
            {Left, Rest}
    end;
js_parse_binop_loop(Left, Rest, _SubFn, _Ops) ->
    {Left, Rest}.

js_parse_unary([{punc, <<"!">>} | Rest]) ->
    {E, R} = js_parse_unary(Rest),
    {{unop, <<"!">>, E}, R};
js_parse_unary([{punc, <<"-">>} | Rest]) ->
    {E, R} = js_parse_unary(Rest),
    {{unop, <<"-">>, E}, R};
js_parse_unary([{punc, <<"+">>} | Rest]) ->
    {E, R} = js_parse_unary(Rest),
    {{unop, <<"+">>, E}, R};
js_parse_unary([{kw, typeof} | Rest]) ->
    {E, R} = js_parse_unary(Rest),
    {{unop, <<"typeof">>, E}, R};
js_parse_unary([{kw, delete} | Rest]) ->
    {E, R} = js_parse_unary(Rest),
    {{unop, <<"delete">>, E}, R};
js_parse_unary([{kw, await} | Rest]) ->
    {E, R} = js_parse_unary(Rest),
    {{unop, <<"await">>, E}, R};
js_parse_unary([{kw, new} | Rest]) ->
    {Ctor, R1} = js_parse_postfix_no_call(Rest),
    case R1 of
        [{punc, <<"(">>} | T] ->
            {Args, R2} = parse_arg_list(T, []),
            {{new_expr, Ctor, Args}, R2};
        _ ->
            {{new_expr, Ctor, []}, R1}
    end;
js_parse_unary(Toks) ->
    js_parse_postfix(Toks).

js_parse_postfix_no_call(Toks) ->
    {Prim, Rest} = js_parse_primary(Toks),
    js_parse_member_only(Prim, Rest).

js_parse_member_only(Expr, [{punc, <<".">>}, {id, Prop} | Rest]) ->
    js_parse_member_only({member, Expr, Prop}, Rest);
js_parse_member_only(Expr, Rest) ->
    {Expr, Rest}.

js_parse_postfix(Toks) ->
    {Prim, Rest} = js_parse_primary(Toks),
    js_parse_postfix_loop(Prim, Rest).

js_parse_postfix_loop(Expr, [{punc, <<".">>}, Tok | Rest]) ->
    Prop = tok_as_prop(Tok),
    js_parse_postfix_loop({member, Expr, Prop}, Rest);
js_parse_postfix_loop(Expr, [{punc, <<"[">>} | Rest]) ->
    {Idx, [{punc, <<"]">>} | Rest2]} = js_parse_expr(Rest),
    js_parse_postfix_loop({index, Expr, Idx}, Rest2);
js_parse_postfix_loop(Expr, [{punc, <<"(">>} | Rest]) ->
    {Args, Rest2} = parse_arg_list(Rest, []),
    js_parse_postfix_loop({call, Expr, Args}, Rest2);
js_parse_postfix_loop(Expr, [{op, <<"++">>} | Rest]) ->
    {{post_inc, Expr}, Rest};
js_parse_postfix_loop(Expr, [{op, <<"--">>} | Rest]) ->
    {{post_dec, Expr}, Rest};
js_parse_postfix_loop(Expr, Rest) ->
    {Expr, Rest}.

tok_as_prop({id, Name}) -> Name;
tok_as_prop({kw, K}) -> atom_to_binary(K, utf8);
tok_as_prop({bool, true}) -> <<"true">>;
tok_as_prop({bool, false}) -> <<"false">>;
tok_as_prop(null) -> <<"null">>;
tok_as_prop(undefined) -> <<"undefined">>;
tok_as_prop({str, S}) -> S;
tok_as_prop({num, N}) -> ?H:to_bin(N);
tok_as_prop(_) -> <<>>.

parse_arg_list([{punc, <<")">>} | Rest], Acc) ->
    {lists:reverse(Acc), Rest};
parse_arg_list(Toks, Acc) ->
    {Expr, Rest} = js_parse_expr(Toks),
    case Rest of
        [{punc, <<",">>}, {punc, <<")">>} | Tail] -> {lists:reverse([Expr | Acc]), Tail};
        [{punc, <<",">>} | Tail] -> parse_arg_list(Tail, [Expr | Acc]);
        [{punc, <<")">>} | Tail] -> {lists:reverse([Expr | Acc]), Tail}
    end.

js_parse_primary([{num, N} | Rest]) -> {{lit, N}, Rest};
js_parse_primary([{str, S} | Rest]) -> {{lit, S}, Rest};
js_parse_primary([{bool, B} | Rest]) -> {{lit, B}, Rest};
js_parse_primary([null | Rest]) -> {{lit, null}, Rest};
js_parse_primary([undefined | Rest]) -> {{lit, undefined}, Rest};
js_parse_primary([{kw, this} | Rest]) -> {this_expr, Rest};
js_parse_primary([{id, <<"async">>}, {kw, function} | Rest]) ->
    Rest1 = case Rest of
        [{id, _} | T] -> T;
        _ -> Rest
    end,
    [{punc, <<"(">>} | Rest2] = Rest1,
    {Params, Rest3} = parse_param_list(Rest2, []),
    {Body, Rest4} = js_parse_stmt(Rest3),
    {{async_fn_expr, Params, Body}, Rest4};
js_parse_primary([{id, Name} | Rest]) -> {{var, Name}, Rest};
js_parse_primary([{punc, <<"(">>} | Rest]) ->
    {E, [{punc, <<")">>} | Rest2]} = js_parse_expr(Rest),
    {E, Rest2};
js_parse_primary([{punc, <<"[">>} | Rest]) ->
    parse_arr_lit(Rest, []);
js_parse_primary([{punc, <<"{">>} | Rest]) ->
    parse_obj_lit(Rest, []);
js_parse_primary([{kw, function} | Rest]) ->
    Rest1 = case Rest of
        [{id, _} | T] -> T;
        _ -> Rest
    end,
    [{punc, <<"(">>} | Rest2] = Rest1,
    {Params, Rest3} = parse_param_list(Rest2, []),
    {Body, Rest4} = js_parse_stmt(Rest3),
    {{fn_expr, Params, Body}, Rest4};
js_parse_primary(Toks) ->
    ?H:throw_error(<<"SyntaxError">>, iolist_to_binary(io_lib:format("Unexpected token: ~p", [hd(Toks)]))).

parse_arr_lit([{punc, <<"]">>} | Rest], Acc) ->
    {{arr_lit, lists:reverse(Acc)}, Rest};
parse_arr_lit(Toks, Acc) ->
    {E, Rest} = js_parse_expr(Toks),
    case Rest of
        [{punc, <<",">>}, {punc, <<"]">>} | Tail] -> {{arr_lit, lists:reverse([E | Acc])}, Tail};
        [{punc, <<",">>} | Tail] -> parse_arr_lit(Tail, [E | Acc]);
        [{punc, <<"]">>} | Tail] -> {{arr_lit, lists:reverse([E | Acc])}, Tail}
    end.

parse_obj_lit([{punc, <<"}">>} | Rest], Acc) ->
    {{obj_lit, lists:reverse(Acc)}, Rest};
parse_obj_lit([KeyTok, {punc, <<":">>} | Rest], Acc) ->
    Key = tok_as_prop(KeyTok),
    {Val, Rest2} = js_parse_expr(Rest),
    Rest3 = case Rest2 of [{punc, <<",">>} | T] -> T; _ -> Rest2 end,
    parse_obj_lit(Rest3, [{Key, Val} | Acc]);
parse_obj_lit([{id, Key} | Rest], Acc) ->
    Rest2 = case Rest of [{punc, <<",">>} | T] -> T; _ -> Rest end,
    parse_obj_lit(Rest2, [{Key, {var, Key}} | Acc]).

%% Evaluator
js_eval_stmts([], Env, LastVal) -> {LastVal, Env};
js_eval_stmts([Stmt | Rest], Env, _LastVal) ->
    case js_eval_stmt(Stmt, Env) of
        {{ret, V}, Env2} -> {{ret, V}, Env2};
        {Val, Env2} -> js_eval_stmts(Rest, Env2, Val)
    end.

js_eval_stmt({block, Stmts}, Env) ->
    js_eval_stmts(Stmts, Env, undefined);
js_eval_stmt({expr_stmt, Expr}, Env) ->
    js_eval_expr(Expr, Env);
js_eval_stmt({decl, _Kind, Name, InitExpr}, Env) ->
    {Val, Env2} = js_eval_expr(InitExpr, Env),
    Env3 = env_define(Name, Val, Env2),
    {undefined, Env3};
js_eval_stmt({decl_obj, _Kind, Bindings, InitExpr}, Env) ->
    {ObjVal, Env2} = js_eval_expr(InitExpr, Env),
    Env3 = lists:foldl(fun({Key, Alias}, E) ->
        env_define(Alias, ?H:get(ObjVal, Key), E)
    end, Env2, Bindings),
    {undefined, Env3};
js_eval_stmt({fn_decl, Name, Params, Body}, Env) ->
    FnVal = make_eval_fn(Params, Body, Env, false, false),
    {undefined, env_define(Name, FnVal, Env)};
js_eval_stmt({async_fn_decl, Name, Params, Body}, Env) ->
    FnVal = make_eval_fn(Params, Body, Env, true, false),
    {undefined, env_define(Name, FnVal, Env)};
js_eval_stmt({return, Expr}, Env) ->
    {Val, Env2} = js_eval_expr(Expr, Env),
    {{ret, Val}, Env2};
js_eval_stmt({throw_stmt, Expr}, Env) ->
    {Val, _} = js_eval_expr(Expr, Env),
    tsbeam_rt:throw_js(Val);
js_eval_stmt({if_stmt, Cond, ThenS, ElseS}, Env) ->
    {CVal, Env2} = js_eval_expr(Cond, Env),
    case ?H:to_bool(CVal) of
        true -> js_eval_stmt(ThenS, Env2);
        false ->
            case ElseS of
                undefined -> {undefined, Env2};
                _ -> js_eval_stmt(ElseS, Env2)
            end
    end;
js_eval_stmt({while_stmt, Cond, Body}, Env) ->
    js_eval_while(Cond, Body, Env, undefined);
js_eval_stmt({for_stmt, Init, Cond, Update, Body}, Env) ->
    Env1 = case Init of
        undefined -> Env;
        _ -> element(2, js_eval_stmt(Init, Env))
    end,
    js_eval_for(Cond, Update, Body, Env1, undefined);
js_eval_stmt({try_catch, TryB, ErrVar, CatchB}, Env) ->
    try
        js_eval_stmt(TryB, Env)
    catch
        throw:{ts_throw, E} ->
            EnvC = case ErrVar of undefined -> Env; _ -> env_define(ErrVar, E, Env) end,
            js_eval_stmt(CatchB, EnvC);
        Class:Reason:Stack ->
            E = tsbeam_rt:catch_error(Class, Reason, Stack),
            EnvC = case ErrVar of undefined -> Env; _ -> env_define(ErrVar, E, Env) end,
            js_eval_stmt(CatchB, EnvC)
    end.

js_eval_while(Cond, Body, Env, Last) ->
    {CVal, Env1} = js_eval_expr(Cond, Env),
    case ?H:to_bool(CVal) of
        false -> {Last, Env1};
        true ->
            case js_eval_stmt(Body, Env1) of
                {{ret, V}, Env2} -> {{ret, V}, Env2};
                {V, Env2} -> js_eval_while(Cond, Body, Env2, V)
            end
    end.

js_eval_for(Cond, Update, Body, Env, Last) ->
    {CVal, Env1} = js_eval_expr(Cond, Env),
    case ?H:to_bool(CVal) of
        false -> {Last, Env1};
        true ->
            case js_eval_stmt(Body, Env1) of
                {{ret, V}, Env2} -> {{ret, V}, Env2};
                {V, Env2} ->
                    Env3 = case Update of
                        undefined -> Env2;
                        _ -> element(2, js_eval_expr(Update, Env2))
                    end,
                    js_eval_for(Cond, Update, Body, Env3, V)
            end
    end.

js_eval_expr(this_expr, Env) ->
    {maps:get(this, Env, maps:get(sandbox, Env)), Env};
js_eval_expr({lit, V}, Env) -> {V, Env};
js_eval_expr({var, Name}, Env) -> {env_lookup(Name, Env), Env};
js_eval_expr({arr_lit, Exprs}, Env) ->
    {Vals, Env2} = eval_expr_list(Exprs, Env, []),
    {?H:list_to_arr(Vals), Env2};
js_eval_expr({obj_lit, Pairs}, Env) ->
    {EvalPairs, Env2} = lists:foldl(fun({K, E}, {PAcc, EAcc}) ->
        {V, EAcc2} = js_eval_expr(E, EAcc),
        {[{K, V} | PAcc], EAcc2}
    end, {[], Env}, Pairs),
    {?H:new_obj(lists:reverse(EvalPairs)), Env2};
js_eval_expr({fn_expr, Params, Body}, Env) ->
    {make_eval_fn(Params, Body, Env, false, false), Env};
js_eval_expr({async_fn_expr, Params, Body}, Env) ->
    {make_eval_fn(Params, Body, Env, true, false), Env};
js_eval_expr({arrow_expr, Params, Body}, Env) ->
    {make_eval_fn(Params, Body, Env, false, true), Env};
js_eval_expr({async_arrow_expr, Params, Body}, Env) ->
    {make_eval_fn(Params, Body, Env, true, true), Env};
js_eval_expr({member, ObjExpr, Prop}, Env) ->
    {Obj, Env2} = js_eval_expr(ObjExpr, Env),
    {?H:get(Obj, Prop), Env2};
js_eval_expr({index, ObjExpr, IdxExpr}, Env) ->
    {Obj, Env2} = js_eval_expr(ObjExpr, Env),
    {Idx, Env3} = js_eval_expr(IdxExpr, Env2),
    {?H:get(Obj, Idx), Env3};
js_eval_expr({call, {member, ObjExpr, Prop}, ArgExprs}, Env) ->
    {Obj, Env1} = js_eval_expr(ObjExpr, Env),
    {Args, Env2} = eval_expr_list(ArgExprs, Env1, []),
    {?H:call_method(Obj, Prop, Args), Env2};
js_eval_expr({call, FnExpr, ArgExprs}, Env) ->
    {Fn, Env1} = js_eval_expr(FnExpr, Env),
    {Args, Env2} = eval_expr_list(ArgExprs, Env1, []),
    {?H:call(Fn, undefined, Args), Env2};
js_eval_expr({new_expr, CtorExpr, ArgExprs}, Env) ->
    {Ctor, Env1} = js_eval_expr(CtorExpr, Env),
    {Args, Env2} = eval_expr_list(ArgExprs, Env1, []),
    {?H:construct(Ctor, Args), Env2};
js_eval_expr({unop, <<"!">>, E}, Env) ->
    {V, Env2} = js_eval_expr(E, Env),
    {tsbeam_js:log_not(V), Env2};
js_eval_expr({unop, <<"-">>, E}, Env) ->
    {V, Env2} = js_eval_expr(E, Env),
    {tsbeam_js:neg(V), Env2};
js_eval_expr({unop, <<"+">>, E}, Env) ->
    {V, Env2} = js_eval_expr(E, Env),
    {tsbeam_js:pos(V), Env2};
js_eval_expr({unop, <<"typeof">>, {var, Name}}, Env) ->
    {tsbeam_js:typeof(env_lookup(Name, Env)), Env};
js_eval_expr({unop, <<"typeof">>, E}, Env) ->
    {V, Env2} = js_eval_expr(E, Env),
    {tsbeam_js:typeof(V), Env2};
js_eval_expr({unop, <<"delete">>, {member, ObjExpr, Prop}}, Env) ->
    {Obj, Env2} = js_eval_expr(ObjExpr, Env),
    {tsbeam_js:del_prop(Obj, Prop), Env2};
js_eval_expr({unop, <<"delete">>, {index, ObjExpr, IdxExpr}}, Env) ->
    {Obj, Env2} = js_eval_expr(ObjExpr, Env),
    {Idx, Env3} = js_eval_expr(IdxExpr, Env2),
    {tsbeam_js:del_prop(Obj, Idx), Env3};
js_eval_expr({unop, <<"delete">>, {var, Name}}, #{sandbox := Sandbox} = Env) ->
    {tsbeam_js:del_prop(Sandbox, Name), Env};
js_eval_expr({unop, <<"delete">>, E}, Env) ->
    {_, Env2} = js_eval_expr(E, Env),
    {true, Env2};
js_eval_expr({unop, <<"await">>, E}, Env) ->
    {V, Env2} = js_eval_expr(E, Env),
    {tsbeam_rt:await(V), Env2};
js_eval_expr({ternary, C, T, F}, Env) ->
    {CV, Env1} = js_eval_expr(C, Env),
    case ?H:to_bool(CV) of
        true -> js_eval_expr(T, Env1);
        false -> js_eval_expr(F, Env1)
    end;
js_eval_expr({binop, <<"&&">>, L, R}, Env) ->
    {LV, Env1} = js_eval_expr(L, Env),
    case ?H:to_bool(LV) of
        false -> {LV, Env1};
        true -> js_eval_expr(R, Env1)
    end;
js_eval_expr({binop, <<"||">>, L, R}, Env) ->
    {LV, Env1} = js_eval_expr(L, Env),
    case ?H:to_bool(LV) of
        true -> {LV, Env1};
        false -> js_eval_expr(R, Env1)
    end;
js_eval_expr({binop, <<"??">>, L, R}, Env) ->
    {LV, Env1} = js_eval_expr(L, Env),
    case ?H:is_nullish(LV) of
        false -> {LV, Env1};
        true -> js_eval_expr(R, Env1)
    end;
js_eval_expr({binop, Op, L, R}, Env) ->
    {LV, Env1} = js_eval_expr(L, Env),
    {RV, Env2} = js_eval_expr(R, Env1),
    Res = case Op of
        <<"+">> -> tsbeam_js:add(LV, RV);
        <<"-">> -> tsbeam_js:sub(LV, RV);
        <<"*">> -> tsbeam_js:mul(LV, RV);
        <<"/">> -> tsbeam_js:div_op(LV, RV);
        <<"%">> -> tsbeam_js:rem_op(LV, RV);
        <<"**">> -> tsbeam_js:pow(LV, RV);
        <<"===">> -> tsbeam_js:strict_eq(LV, RV);
        <<"!==">> -> tsbeam_js:strict_neq(LV, RV);
        <<"==">> -> tsbeam_js:eq(LV, RV);
        <<"!=">> -> tsbeam_js:neq(LV, RV);
        <<"<">> -> tsbeam_js:lt(LV, RV);
        <<"<=">> -> tsbeam_js:lte(LV, RV);
        <<">">> -> tsbeam_js:gt(LV, RV);
        <<">=">> -> tsbeam_js:gte(LV, RV)
    end,
    {Res, Env2};
js_eval_expr({post_inc, Target}, Env) ->
    {Old, Env1} = js_eval_expr(Target, Env),
    New = tsbeam_js:add(Old, 1),
    {_, Env2} = assign_target(Target, New, Env1),
    {Old, Env2};
js_eval_expr({post_dec, Target}, Env) ->
    {Old, Env1} = js_eval_expr(Target, Env),
    New = tsbeam_js:sub(Old, 1),
    {_, Env2} = assign_target(Target, New, Env1),
    {Old, Env2};
js_eval_expr({assign, Op, Target, ValExpr}, Env) ->
    {RVal, Env1} = js_eval_expr(ValExpr, Env),
    NewVal = case Op of
        <<"=">> -> RVal;
        _ ->
            {Old, _} = js_eval_expr(Target, Env1),
            case Op of
                <<"+=">> -> tsbeam_js:add(Old, RVal);
                <<"-=">> -> tsbeam_js:sub(Old, RVal);
                <<"*=">> -> tsbeam_js:mul(Old, RVal);
                <<"/=">> -> tsbeam_js:div_op(Old, RVal)
            end
    end,
    assign_target(Target, NewVal, Env1).

assign_target({var, Name}, Val, Env) ->
    {Val, env_assign(Name, Val, Env)};
assign_target({member, ObjExpr, Prop}, Val, Env) ->
    {Obj, Env1} = js_eval_expr(ObjExpr, Env),
    ?H:set(Obj, Prop, Val),
    {Val, Env1};
assign_target({index, ObjExpr, IdxExpr}, Val, Env) ->
    {Obj, Env1} = js_eval_expr(ObjExpr, Env),
    {Idx, Env2} = js_eval_expr(IdxExpr, Env1),
    ?H:set(Obj, Idx, Val),
    {Val, Env2}.

eval_expr_list([], Env, Acc) -> {lists:reverse(Acc), Env};
eval_expr_list([E | Rest], Env, Acc) ->
    {V, Env2} = js_eval_expr(E, Env),
    eval_expr_list(Rest, Env2, [V | Acc]).

make_eval_fn(Params, Body, CapturedEnv, IsAsync, IsArrow) ->
    Impl = fun(CallThis, Args) ->
        Locals0 = maps:get(locals, CapturedEnv),
        Locals1 = bind_params(Params, Args, Locals0),
        ThisVal = case IsArrow of
            true -> maps:get(this, CapturedEnv, maps:get(sandbox, CapturedEnv));
            false ->
                case CallThis of
                    undefined -> maps:get(sandbox, CapturedEnv);
                    _ -> CallThis
                end
        end,
        CallEnv = CapturedEnv#{locals => Locals1, this => ThisVal, is_fn => true},
        case js_eval_stmt(Body, CallEnv) of
            {{ret, V}, _} -> V;
            {_, _} -> undefined
        end
    end,
    case IsAsync of
        true -> ?H:async_fn(Impl, <<"evalAsyncFn">>, length(Params));
        false -> ?H:fn(Impl, <<"evalFn">>, length(Params))
    end.

bind_params([], _Args, Locals) -> Locals;
bind_params([P | RestP], [], Locals) -> bind_params(RestP, [], Locals#{P => undefined});
bind_params([P | RestP], [A | RestA], Locals) -> bind_params(RestP, RestA, Locals#{P => A}).

env_define(Name, Val, #{is_fn := true, locals := Locals} = Env) ->
    Env#{locals => Locals#{Name => Val}};
env_define(Name, Val, #{sandbox := Sandbox, locals := Locals} = Env) ->
    ?H:set(Sandbox, Name, Val),
    Env#{locals => Locals#{Name => Val}}.

env_assign(Name, Val, #{is_fn := true, locals := Locals, sandbox := Sandbox} = Env) ->
    case maps:is_key(Name, Locals) of
        true -> Env#{locals => Locals#{Name => Val}};
        false ->
            ?H:set(Sandbox, Name, Val),
            Env
    end;
env_assign(Name, Val, #{sandbox := Sandbox, locals := Locals} = Env) ->
    ?H:set(Sandbox, Name, Val),
    Env#{locals => Locals#{Name => Val}}.

env_lookup(Name, #{locals := Locals, sandbox := Sandbox}) ->
    case maps:find(Name, Locals) of
        {ok, V} -> V;
        error ->
            case ?H:has(Name, Sandbox) of
                true -> ?H:get(Sandbox, Name);
                false -> tsbeam_rt:get_global(Name)
            end
    end.

%%====================================================================
%% 5. module
%%====================================================================

module_exports() ->
    Builtins = ?H:list_to_arr(tsbeam_node_registry:builtin_modules()),
    IsBuiltinFn = ?H:fn(fun(_, Args) ->
        Spec = ?H:to_bin(?H:arg(Args, 0, <<>>)),
        tsbeam_node_registry:is_builtin(Spec)
    end, <<"isBuiltin">>, 1),
    CreateReqFn = ?H:fn(fun(_, Args) ->
        BaseArg = ?H:arg(Args, 0, <<>>),
        tsbeam_rt:cjs_create_require(BaseArg)
    end, <<"createRequire">>, 1),
    FindPkgFn = ?H:fn(fun(_, Args) ->
        StartPath = case ?H:arg(Args, 0) of
            undefined ->
                {ok, Cwd} = file:get_cwd(),
                unicode:characters_to_binary(Cwd, utf8);
            P -> ?H:to_bin(P)
        end,
        find_package_json(StartPath)
    end, <<"findPackageJSON">>, 1),
    ModCtor = ?H:ctor(<<"Module">>, fun(This, Args) ->
        ?H:set(This, <<"id">>, ?H:arg(Args, 0, <<>>)),
        ?H:set(This, <<"exports">>, ?H:new_obj()),
        ?H:set(This, <<"loaded">>, false),
        ?H:set(This, <<"children">>, ?H:list_to_arr([])),
        This
    end, undefined),
    ?H:set(ModCtor, <<"builtinModules">>, Builtins),
    ?H:set(ModCtor, <<"isBuiltin">>, IsBuiltinFn),
    ?H:set(ModCtor, <<"createRequire">>, CreateReqFn),
    ?H:set(ModCtor, <<"_extensions">>, ?H:new_obj()),
    ?H:set(ModCtor, <<"_cache">>, ?H:new_obj()),
    ?H:make_module(ModCtor, [
        {<<"Module">>, ModCtor},
        {<<"builtinModules">>, Builtins},
        {<<"isBuiltin">>, IsBuiltinFn},
        {<<"createRequire">>, CreateReqFn},
        {<<"findPackageJSON">>, FindPkgFn},
        {<<"register">>, ?H:fn(fun(_, _) -> undefined end, <<"register">>, 2)},
        {<<"syncBuiltinESMExports">>, ?H:fn(fun(_, _) -> undefined end, <<"syncBuiltinESMExports">>, 0)}
    ]).

find_package_json(DirBin) ->
    DirStr = binary_to_list(DirBin),
    Candidate = filename:join(DirStr, "package.json"),
    case filelib:is_regular(Candidate) of
        true -> unicode:characters_to_binary(Candidate, utf8);
        false ->
            Parent = filename:dirname(DirStr),
            case Parent =:= DirStr of
                true -> undefined;
                false -> find_package_json(unicode:characters_to_binary(Parent, utf8))
            end
    end.

%%====================================================================
%% 6. v8 (Real BEAM Memory Metrics + Structured Serialize/Deserialize)
%%====================================================================

v8_exports() ->
    ?H:make_module([
        {<<"getHeapStatistics">>, ?H:fn(fun(_, _) ->
            Mem = erlang:memory(),
            Total = proplists:get_value(total, Mem, 0),
            Procs = proplists:get_value(processes, Mem, 0),
            ProcsUsed = proplists:get_value(processes_used, Mem, 0),
            Ets = proplists:get_value(ets, Mem, 0),
            Bin = proplists:get_value(binary, Mem, 0),
            ?H:new_obj([
                {<<"total_heap_size">>, Procs + Ets},
                {<<"total_heap_size_executable">>, proplists:get_value(code, Mem, 0)},
                {<<"total_physical_size">>, Total},
                {<<"total_available_size">>, 4294967296},
                {<<"used_heap_size">>, ProcsUsed + Ets},
                {<<"heap_size_limit">>, 4294967296},
                {<<"malloced_memory">>, Bin},
                {<<"peak_malloced_memory">>, Bin},
                {<<"does_zap_garbage">>, 0},
                {<<"number_of_native_contexts">>, 1},
                {<<"number_of_detached_contexts">>, 0},
                {<<"total_global_handles_size">>, 0},
                {<<"used_global_handles_size">>, 0},
                {<<"external_memory">>, Bin}
            ])
        end, <<"getHeapStatistics">>, 0)},
        {<<"getHeapSpaceStatistics">>, ?H:fn(fun(_, _) ->
            Mem = erlang:memory(),
            Procs = proplists:get_value(processes, Mem, 0),
            ProcsUsed = proplists:get_value(processes_used, Mem, 0),
            Code = proplists:get_value(code, Mem, 0),
            Ets = proplists:get_value(ets, Mem, 0),
            MakeSpace = fun(Name, Size, Used, Avail, Phys) ->
                ?H:new_obj([
                    {<<"space_name">>, Name},
                    {<<"space_size">>, Size},
                    {<<"space_used_size">>, Used},
                    {<<"space_available_size">>, Avail},
                    {<<"physical_space_size">>, Phys}
                ])
            end,
            ?H:list_to_arr([
                MakeSpace(<<"read_only_space">>, 0, 0, 0, 0),
                MakeSpace(<<"new_space">>, 1048576, 0, 1048576, 1048576),
                MakeSpace(<<"old_space">>, Procs, ProcsUsed, 1073741824, Procs),
                MakeSpace(<<"code_space">>, Code, Code, 268435456, Code),
                MakeSpace(<<"large_object_space">>, Ets, Ets, 1073741824, Ets),
                MakeSpace(<<"code_large_object_space">>, 0, 0, 0, 0),
                MakeSpace(<<"new_large_object_space">>, 0, 0, 0, 0),
                MakeSpace(<<"shared_space">>, 0, 0, 0, 0),
                MakeSpace(<<"shared_large_object_space">>, 0, 0, 0, 0),
                MakeSpace(<<"shared_trusted_space">>, 0, 0, 0, 0),
                MakeSpace(<<"shared_trusted_large_object_space">>, 0, 0, 0, 0),
                MakeSpace(<<"trusted_space">>, 0, 0, 0, 0),
                MakeSpace(<<"trusted_large_object_space">>, 0, 0, 0, 0)
            ])
        end, <<"getHeapSpaceStatistics">>, 0)},
        {<<"getHeapCodeStatistics">>, ?H:fn(fun(_, _) ->
            Code = erlang:memory(code),
            ?H:new_obj([
                {<<"code_and_metadata_size">>, Code},
                {<<"bytecode_and_metadata_size">>, Code},
                {<<"external_script_source_size">>, 0},
                {<<"cpu_profiler_metadata_size">>, 0}
            ])
        end, <<"getHeapCodeStatistics">>, 0)},
        {<<"serialize">>, ?H:fn(fun(_, Args) ->
            Val = ?H:arg(Args, 0),
            Snap = v8_snapshot(Val, #{}),
            Bin = term_to_binary({tsbeam_v8_ser, 1, Snap}),
            ?H:from_bytes(Bin)
        end, <<"serialize">>, 1)},
        {<<"deserialize">>, ?H:fn(fun(_, Args) ->
            Bytes = ?H:to_bytes(?H:arg(Args, 0)),
            try binary_to_term(Bytes) of
                {tsbeam_v8_ser, 1, Snap} -> v8_restore(Snap);
                Other -> Other
            catch
                _:_ -> ?H:throw_error(<<"Error">>, <<"Unable to deserialize cloned data.">>)
            end
        end, <<"deserialize">>, 1)},
        {<<"cachedDataVersionTag">>, ?H:fn(fun(_, _) -> 29000001 end, <<"cachedDataVersionTag">>, 0)}
    ]).

v8_snapshot({ts_arr, Ref} = Arr, Seen) ->
    case maps:is_key(Ref, Seen) of
        true -> {ser_lit, undefined};
        false ->
            Seen2 = Seen#{Ref => true},
            {ser_arr, [v8_snapshot(E, Seen2) || E <- ?H:arr_to_list(Arr)]}
    end;
v8_snapshot({ts_date, _} = D, _Seen) ->
    {ser_date, ?H:call_method(D, <<"getTime">>, [])};
v8_snapshot({ts_regexp, _} = R, _Seen) ->
    {ser_regexp, ?H:get(R, <<"source">>, <<>>), ?H:get(R, <<"flags">>, <<>>)};
v8_snapshot({ts_buf, _} = B, _Seen) ->
    {ser_buf, tsbeam_node_buffer:get_bytes(B)};
v8_snapshot({ts_typed_arr, _} = TA, _Seen) ->
    {ser_buf, tsbeam_node_buffer:get_bytes(TA)};
v8_snapshot({ts_obj, Ref} = Obj, Seen) ->
    case ?H:is_buffer(Obj) of
        true -> {ser_buf, tsbeam_node_buffer:get_bytes(Obj)};
        false ->
            case maps:is_key(Ref, Seen) of
                true -> {ser_lit, undefined};
                false ->
                    Seen2 = Seen#{Ref => true},
                    Pairs = [{K, v8_snapshot(?H:get(Obj, K), Seen2)} || K <- ?H:obj_keys(Obj)],
                    {ser_obj, Pairs}
            end
    end;
v8_snapshot(Prim, _Seen) ->
    {ser_lit, Prim}.

v8_restore({ser_lit, V}) -> V;
v8_restore({ser_arr, Elems}) -> ?H:list_to_arr([v8_restore(E) || E <- Elems]);
v8_restore({ser_obj, Pairs}) -> ?H:new_obj([{K, v8_restore(V)} || {K, V} <- Pairs]);
v8_restore({ser_buf, Bytes}) -> ?H:from_bytes(Bytes);
v8_restore({ser_date, Ms}) ->
    DateCtor = tsbeam_rt:get_global(<<"Date">>),
    ?H:construct(DateCtor, [Ms]);
v8_restore({ser_regexp, Src, Flags}) ->
    tsbeam_js:new_regexp(Src, Flags).

%%====================================================================
%% 7. test & test/reporters (Real node:test Runner + Mock)
%%====================================================================

test_exports() ->
    MockObj = make_test_mock_obj(),
    TestFn = ?H:fn(fun(_, Args) -> run_test_entry(normal, Args, MockObj) end, <<"test">>, 3),
    SkipFn = ?H:fn(fun(_, Args) -> run_test_entry(skip, Args, MockObj) end, <<"skip">>, 3),
    TodoFn = ?H:fn(fun(_, Args) -> run_test_entry(todo, Args, MockObj) end, <<"todo">>, 3),
    DescFn = ?H:fn(fun(_, Args) -> run_suite_entry(normal, Args, MockObj) end, <<"describe">>, 3),
    DescSkipFn = ?H:fn(fun(_, Args) -> run_suite_entry(skip, Args, MockObj) end, <<"skip">>, 3),
    DescTodoFn = ?H:fn(fun(_, Args) -> run_suite_entry(todo, Args, MockObj) end, <<"todo">>, 3),
    ?H:set(DescFn, <<"skip">>, DescSkipFn),
    ?H:set(DescFn, <<"todo">>, DescTodoFn),
    ?H:set(DescFn, <<"only">>, DescFn),
    BeforeFn = ?H:fn(fun(_, Args) -> register_hook(before, ?H:arg(Args, 0)) end, <<"before">>, 1),
    AfterFn = ?H:fn(fun(_, Args) -> register_hook('after', ?H:arg(Args, 0)) end, <<"after">>, 1),
    BeforeEachFn = ?H:fn(fun(_, Args) -> register_hook(before_each, ?H:arg(Args, 0)) end, <<"beforeEach">>, 1),
    AfterEachFn = ?H:fn(fun(_, Args) -> register_hook(after_each, ?H:arg(Args, 0)) end, <<"afterEach">>, 1),

    Props = [
        {<<"test">>, TestFn},
        {<<"it">>, TestFn},
        {<<"describe">>, DescFn},
        {<<"suite">>, DescFn},
        {<<"skip">>, SkipFn},
        {<<"todo">>, TodoFn},
        {<<"only">>, TestFn},
        {<<"before">>, BeforeFn},
        {<<"after">>, AfterFn},
        {<<"beforeEach">>, BeforeEachFn},
        {<<"afterEach">>, AfterEachFn},
        {<<"mock">>, MockObj},
        {<<"default">>, TestFn}
    ],
    lists:foreach(fun({K, V}) -> ?H:set(TestFn, K, V) end, Props),
    TestFn.

test_reporters_exports() ->
    MakeRep = fun(Name) ->
        ?H:fn(fun(_, _) ->
            ?H:new_obj([{<<"name">>, Name}])
        end, Name, 1)
    end,
    ?H:make_module([
        {<<"tap">>, MakeRep(<<"tap">>)},
        {<<"spec">>, MakeRep(<<"spec">>)},
        {<<"dot">>, MakeRep(<<"dot">>)},
        {<<"junit">>, MakeRep(<<"junit">>)},
        {<<"lcov">>, MakeRep(<<"lcov">>)}
    ]).

parse_test_args(Args) ->
    case Args of
        [Fn] when element(1, Fn) =:= ts_fn ->
            RawName = ?H:to_bin(?H:get(Fn, <<"name">>, <<>>)),
            Name = case RawName of
                <<>> -> <<"<anonymous>">>;
                _ -> RawName
            end,
            {Name, ?H:new_obj(), Fn};
        [NameVal, Fn] when element(1, Fn) =:= ts_fn ->
            {?H:to_bin(NameVal), ?H:new_obj(), Fn};
        [NameVal, Opts, Fn | _] ->
            {?H:to_bin(NameVal), Opts, Fn};
        [NameVal] ->
            {?H:to_bin(NameVal), ?H:new_obj(), undefined};
        _ ->
            {<<"<anonymous>">>, ?H:new_obj(), undefined}
    end.

register_hook(Kind, Fn) ->
    case ?H:is_callable(Fn) of
        true ->
            Hooks = ?H:state_get({test_hooks, Kind}, []),
            ?H:state_put({test_hooks, Kind}, Hooks ++ [Fn]);
        false -> ok
    end,
    undefined.

current_scope_full_name() ->
    case ?H:state_get(test_name_stack, []) of
        [] -> <<"<root>">>;
        Stack -> iolist_to_binary(lists:join(<<" > ">>, Stack))
    end.

compute_full_name(Name) ->
    case ?H:state_get(test_name_stack, []) of
        [] -> Name;
        Stack -> iolist_to_binary(lists:join(<<" > ">>, Stack ++ [Name]))
    end.

run_suite_entry(Mode, Args, MockObj) ->
    {Name, Opts, Fn} = parse_test_args(Args),
    Skip = Mode =:= skip orelse ?H:to_bool(?H:get(Opts, <<"skip">>, false)),
    Todo = Mode =:= todo orelse ?H:to_bool(?H:get(Opts, <<"todo">>, false)),
    case Skip orelse Todo orelse (not ?H:is_callable(Fn)) of
        true ->
            Tag = case Todo of true -> <<"# TODO ">>; false -> <<"# SKIP ">> end,
            io:put_chars(standard_io, <<Tag/binary, Name/binary, "\n">>),
            ?H:resolved_promise(undefined);
        false ->
            %% Flush any outer/root before() hooks before entering this suite
            flush_pending_before_hooks(MockObj),
            %% Save & isolate suite hooks and name stack
            PrevHooks = {
                ?H:state_get({test_hooks, before}, []),
                ?H:state_get({test_hooks, 'after'}, []),
                ?H:state_get({test_hooks, before_each}, []),
                ?H:state_get({test_hooks, after_each}, [])
            },
            PrevStack = ?H:state_get(test_name_stack, []),
            PrevSuiteProms = ?H:state_get(test_suite_proms, undefined),
            SuitePromsRef = ?H:state_new([]),
            ?H:state_put(test_suite_proms, SuitePromsRef),
            FullName = compute_full_name(Name),
            ?H:state_put(test_name_stack, PrevStack ++ [Name]),
            ?H:state_put({test_hooks, before}, []),
            ?H:state_put({test_hooks, 'after'}, []),
            ?H:state_put({test_hooks, before_each}, []),
            ?H:state_put({test_hooks, after_each}, []),
            io:put_chars(standard_io, <<"# Subtest: ", Name/binary, "\n">>),
            {Ctx, LocalAfterRef} = make_test_ctx(Name, FullName, MockObj),
            Res = try
                ?H:call(Fn, undefined, [Ctx])
            catch
                throw:{ts_throw, E} ->
                    ?H:set(Ctx, <<"passed">>, false),
                    mark_test_failure(),
                    io:put_chars(standard_error, <<"not ok - ", Name/binary, ": ", (?H:to_bin(E))/binary, "\n">>),
                    restore_suite_state(PrevHooks, PrevStack, PrevSuiteProms, LocalAfterRef, SuitePromsRef),
                    tsbeam_rt:throw_js(E);
                Class:Reason:Stack ->
                    ?H:set(Ctx, <<"passed">>, false),
                    mark_test_failure(),
                    E = tsbeam_rt:catch_error(Class, Reason, Stack),
                    io:put_chars(standard_error, <<"not ok - ", Name/binary, ": ", (?H:to_bin(E))/binary, "\n">>),
                    restore_suite_state(PrevHooks, PrevStack, PrevSuiteProms, LocalAfterRef, SuitePromsRef),
                    tsbeam_rt:throw_js(E)
            end,
            %% Run any pending before hooks if suite had no subtests
            flush_pending_before_hooks(MockObj),
            LocalAfter = ?H:state_get(LocalAfterRef, []),
            AfterHooks = ?H:state_get({test_hooks, 'after'}, []),
            ChildProms = lists:reverse(?H:state_get(SuitePromsRef, [])),
            restore_suite_state(PrevHooks, PrevStack, PrevSuiteProms, LocalAfterRef, SuitePromsRef),
            AllProms = case ?H:is_callable(?H:get(Res, <<"then">>)) of
                true -> ChildProms ++ [Res];
                false -> ChildProms
            end,
            RunSuiteAfter = fun() ->
                lists:foreach(fun(H) -> ?H:call(H, undefined, [Ctx]) end, LocalAfter),
                lists:foreach(fun(H) -> ?H:call(H, undefined, [Ctx]) end, AfterHooks)
            end,
            case AllProms of
                [] ->
                    RunSuiteAfter(),
                    ?H:resolved_promise(undefined);
                _ ->
                    {SuiteProm, SuiteResolve, SuiteReject} = ?H:make_deferred(),
                    chain_suite_promises(AllProms, fun() ->
                        try
                            RunSuiteAfter(),
                            SuiteResolve(undefined)
                        catch
                            throw:{ts_throw, AE} ->
                                mark_test_failure(),
                                SuiteReject(AE);
                            AC:AR:AS ->
                                mark_test_failure(),
                                SuiteReject(tsbeam_rt:catch_error(AC, AR, AS))
                        end
                    end),
                    case PrevSuiteProms of
                        undefined -> ok;
                        ParentRef ->
                            ?H:state_put(ParentRef, [SuiteProm | ?H:state_get(ParentRef, [])])
                    end,
                    SuiteProm
            end
    end.

restore_suite_state({PB, PA, PBE, PAE}, PrevStack, PrevSuiteProms, LocalAfterRef, SuitePromsRef) ->
    ?H:state_del(LocalAfterRef),
    ?H:state_del(SuitePromsRef),
    ?H:state_put({test_hooks, before}, PB),
    ?H:state_put({test_hooks, 'after'}, PA),
    ?H:state_put({test_hooks, before_each}, PBE),
    ?H:state_put({test_hooks, after_each}, PAE),
    ?H:state_put(test_name_stack, PrevStack),
    ?H:state_put(test_suite_proms, PrevSuiteProms),
    ok.

chain_suite_promises([], DoneFun) ->
    DoneFun();
chain_suite_promises([P | Rest], DoneFun) ->
    NextFn = ?H:fn(fun(_, _) ->
        chain_suite_promises(Rest, DoneFun),
        undefined
    end, <<"suiteNext">>, 1),
    ?H:call_method(P, <<"then">>, [NextFn, NextFn]),
    ok.

flush_pending_before_hooks(MockObj) ->
    case ?H:state_get({test_hooks, before}, []) of
        [] -> ok;
        Hooks ->
            ?H:state_put({test_hooks, before}, []),
            ScopeFull = current_scope_full_name(),
            {HookCtx, _} = make_test_ctx(ScopeFull, ScopeFull, MockObj),
            lists:foreach(fun(H) -> ?H:call(H, undefined, [HookCtx]) end, Hooks)
    end.

mark_test_failure() ->
    try
        Proc = tsbeam_node_process:process_object(),
        case ?H:get(Proc, <<"exitCode">>) of
            C when is_integer(C), C =/= 0 -> ok;
            _ -> ?H:set(Proc, <<"exitCode">>, 1)
        end
    catch _:_ -> ok
    end.

run_test_entry(Mode, Args, MockObj) ->
    {Name, Opts, Fn} = parse_test_args(Args),
    Skip = Mode =:= skip orelse ?H:to_bool(?H:get(Opts, <<"skip">>, false)),
    Todo = Mode =:= todo orelse ?H:to_bool(?H:get(Opts, <<"todo">>, false)),
    TestNum = next_test_num(),
    case {Skip, Todo} of
        {true, _} ->
            io:put_chars(standard_io, <<"ok ", (integer_to_binary(TestNum))/binary, " - ", Name/binary, " # SKIP\n">>),
            ?H:resolved_promise(undefined);
        {_, true} ->
            io:put_chars(standard_io, <<"ok ", (integer_to_binary(TestNum))/binary, " - ", Name/binary, " # TODO\n">>),
            ?H:resolved_promise(undefined);
        _ ->
            %% Run pending suite/root before() hooks once before first test
            flush_pending_before_hooks(MockObj),
            PrevStack = ?H:state_get(test_name_stack, []),
            FullName = compute_full_name(Name),
            {Ctx, LocalAfterRef} = make_test_ctx(Name, FullName, MockObj),
            %% Run beforeEach hooks
            BeforeEach = ?H:state_get({test_hooks, before_each}, []),
            lists:foreach(fun(H) -> ?H:call(H, undefined, [Ctx]) end, BeforeEach),
            AfterEach = ?H:state_get({test_hooks, after_each}, []),
            RunCleanups = fun() ->
                LocalAfter = ?H:state_get(LocalAfterRef, []),
                ?H:state_del(LocalAfterRef),
                lists:foreach(fun(H) -> ?H:call(H, undefined, [Ctx]) end, LocalAfter),
                lists:foreach(fun(H) -> ?H:call(H, undefined, [Ctx]) end, AfterEach)
            end,
            {Prom, Resolve, Reject} = ?H:make_deferred(),
            ?H:state_put(test_name_stack, PrevStack ++ [Name]),
            try
                Ret = case ?H:is_callable(Fn) of
                    true -> ?H:call(Fn, undefined, [Ctx]);
                    false -> undefined
                end,
                ?H:state_put(test_name_stack, PrevStack),
                case ?H:is_callable(?H:get(Ret, <<"then">>)) of
                    true ->
                        case ?H:state_get(test_suite_proms, undefined) of
                            undefined -> ok;
                            SRef -> ?H:state_put(SRef, [Prom | ?H:state_get(SRef, [])])
                        end,
                        OnOk = ?H:fn(fun(_, _) ->
                            RunCleanups(),
                            io:put_chars(standard_io, <<"ok ", (integer_to_binary(TestNum))/binary, " - ", Name/binary, "\n">>),
                            Resolve(undefined),
                            undefined
                        end, <<"testOk">>, 1),
                        OnErr = ?H:fn(fun(_, A) ->
                            Err = ?H:arg(A, 0),
                            ?H:set(Ctx, <<"passed">>, false),
                            mark_test_failure(),
                            RunCleanups(),
                            io:put_chars(standard_error, <<"not ok ", (integer_to_binary(TestNum))/binary, " - ", Name/binary, "\n  # ", (?H:to_bin(Err))/binary, "\n">>),
                            Reject(Err),
                            undefined
                        end, <<"testErr">>, 1),
                        ?H:call_method(Ret, <<"then">>, [OnOk, OnErr]);
                    false ->
                        RunCleanups(),
                        io:put_chars(standard_io, <<"ok ", (integer_to_binary(TestNum))/binary, " - ", Name/binary, "\n">>),
                        Resolve(undefined)
                end
            catch
                throw:{ts_throw, Err} ->
                    ?H:state_put(test_name_stack, PrevStack),
                    ?H:set(Ctx, <<"passed">>, false),
                    mark_test_failure(),
                    RunCleanups(),
                    io:put_chars(standard_error, <<"not ok ", (integer_to_binary(TestNum))/binary, " - ", Name/binary, "\n  # ", (?H:to_bin(Err))/binary, "\n">>),
                    Reject(Err);
                Class:Reason:Stack ->
                    ?H:state_put(test_name_stack, PrevStack),
                    ?H:set(Ctx, <<"passed">>, false),
                    mark_test_failure(),
                    Err = tsbeam_rt:catch_error(Class, Reason, Stack),
                    RunCleanups(),
                    io:put_chars(standard_error, <<"not ok ", (integer_to_binary(TestNum))/binary, " - ", Name/binary, "\n  # ", (?H:to_bin(Err))/binary, "\n">>),
                    Reject(Err)
            end,
            Prom
    end.

make_test_ctx(Name, FullName, MockObj) ->
    LocalAfterRef = ?H:state_new([]),
    PlanRef = ?H:state_new(undefined),
    AssertObj = try tsbeam_node_assert:strict_exports() catch _:_ -> ?H:new_obj() end,
    Ctx = ?H:new_obj([
        {<<"name">>, Name},
        {<<"fullName">>, FullName},
        {<<"passed">>, true},
        {<<"attempt">>, 0},
        {<<"mock">>, MockObj},
        {<<"assert">>, AssertObj},
        {<<"test">>, ?H:fn(fun(_, Args) -> run_test_entry(normal, Args, MockObj) end, <<"test">>, 3)},
        {<<"plan">>, ?H:fn(fun(_, Args) ->
            N = ?H:to_int(?H:arg(Args, 0), 0),
            ?H:state_put(PlanRef, N),
            undefined
        end, <<"plan">>, 1)},
        {<<"skip">>, ?H:fn(fun(_, Args) ->
            Msg = ?H:to_bin(?H:arg(Args, 0, <<>>)),
            io:put_chars(standard_io, <<"# SKIP ", Msg/binary, "\n">>),
            undefined
        end, <<"skip">>, 1)},
        {<<"todo">>, ?H:fn(fun(_, Args) ->
            Msg = ?H:to_bin(?H:arg(Args, 0, <<>>)),
            io:put_chars(standard_io, <<"# TODO ", Msg/binary, "\n">>),
            undefined
        end, <<"todo">>, 1)},
        {<<"diagnostic">>, ?H:fn(fun(_, Args) ->
            Msg = ?H:to_bin(?H:arg(Args, 0, <<>>)),
            io:put_chars(standard_io, <<"# ", Msg/binary, "\n">>),
            undefined
        end, <<"diagnostic">>, 1)},
        {<<"before">>, ?H:fn(fun(_, Args) -> register_hook(before, ?H:arg(Args, 0)) end, <<"before">>, 1)},
        {<<"after">>, ?H:fn(fun(_, Args) ->
            Fn = ?H:arg(Args, 0),
            case ?H:is_callable(Fn) of
                true -> ?H:state_put(LocalAfterRef, ?H:state_get(LocalAfterRef, []) ++ [Fn]);
                false -> ok
            end,
            undefined
        end, <<"after">>, 1)},
        {<<"beforeEach">>, ?H:fn(fun(_, Args) -> register_hook(before_each, ?H:arg(Args, 0)) end, <<"beforeEach">>, 1)},
        {<<"afterEach">>, ?H:fn(fun(_, Args) -> register_hook(after_each, ?H:arg(Args, 0)) end, <<"afterEach">>, 1)}
    ]),
    {Ctx, LocalAfterRef}.

next_test_num() ->
    N = ?H:state_get(test_runner_num, 0) + 1,
    ?H:state_put(test_runner_num, N),
    N.

make_test_mock_obj() ->
    TrackedRef = ?H:state_new([]),
    MakeMockFn = fun(OrigImpl, RestoreInfo) ->
        CallsRef = ?H:state_new([]),
        ImplRef = ?H:state_new(OrigImpl),
        MockFn = ?H:fn(fun(CallThis, CallArgs) ->
            Impl = ?H:state_get(ImplRef),
            Res = try
                case ?H:is_callable(Impl) of
                    true -> {ok, ?H:call(Impl, CallThis, CallArgs)};
                    false -> {ok, undefined}
                end
            catch
                throw:{ts_throw, E} -> {err, E};
                Class:Reason:Stack -> {err, tsbeam_rt:catch_error(Class, Reason, Stack)}
            end,
            CallRec = case Res of
                {ok, R} ->
                    ?H:new_obj([
                        {<<"arguments">>, ?H:list_to_arr(CallArgs)},
                        {<<"result">>, R},
                        {<<"error">>, undefined},
                        {<<"this">>, CallThis}
                    ]);
                {err, E2} ->
                    ?H:new_obj([
                        {<<"arguments">>, ?H:list_to_arr(CallArgs)},
                        {<<"result">>, undefined},
                        {<<"error">>, E2},
                        {<<"this">>, CallThis}
                    ])
            end,
            ?H:state_put(CallsRef, ?H:state_get(CallsRef, []) ++ [CallRec]),
            case Res of
                {ok, Val} -> Val;
                {err, Err} -> tsbeam_rt:throw_js(Err)
            end
        end, <<"mockFn">>, 0),
        MockMeta = ?H:new_obj([
            {<<"callCount">>, ?H:fn(fun(_, _) -> length(?H:state_get(CallsRef, [])) end, <<"callCount">>, 0)},
            {<<"resetCalls">>, ?H:fn(fun(_, _) -> ?H:state_put(CallsRef, []), undefined end, <<"resetCalls">>, 0)},
            {<<"mockImplementation">>, ?H:fn(fun(_, A) -> ?H:state_put(ImplRef, ?H:arg(A, 0)), undefined end, <<"mockImplementation">>, 1)},
            {<<"restore">>, ?H:fn(fun(_, _) ->
                case RestoreInfo of
                    {Obj, Key, OrigVal} -> ?H:set(Obj, Key, OrigVal);
                    none -> ok
                end,
                undefined
            end, <<"restore">>, 0)}
        ]),
        ?H:getter(MockMeta, <<"calls">>, fun(_, _) ->
            ?H:list_to_arr(?H:state_get(CallsRef, []))
        end),
        ?H:set(MockFn, <<"mock">>, MockMeta),
        ?H:state_put(TrackedRef, [{MockMeta, RestoreInfo} | ?H:state_get(TrackedRef, [])]),
        MockFn
    end,

    ResetAll = ?H:fn(fun(_, _) ->
        lists:foreach(fun({Meta, _}) ->
            ?H:call_method(Meta, <<"restore">>, []),
            ?H:call_method(Meta, <<"resetCalls">>, [])
        end, ?H:state_get(TrackedRef, [])),
        ?H:state_put(TrackedRef, []),
        undefined
    end, <<"reset">>, 0),

    ?H:new_obj([
        {<<"fn">>, ?H:fn(fun(_, Args) ->
            Orig = ?H:arg(Args, 0),
            Impl = case ?H:arg(Args, 1) of
                undefined -> Orig;
                I -> I
            end,
            MakeMockFn(Impl, none)
        end, <<"fn">>, 2)},
        {<<"method">>, ?H:fn(fun(_, Args) ->
            Obj = ?H:arg(Args, 0),
            Prop = ?H:to_bin(?H:arg(Args, 1)),
            Orig = ?H:get(Obj, Prop),
            Impl = case ?H:arg(Args, 2) of
                undefined -> Orig;
                I -> I
            end,
            MF = MakeMockFn(Impl, {Obj, Prop, Orig}),
            ?H:set(Obj, Prop, MF),
            MF
        end, <<"method">>, 3)},
        {<<"reset">>, ResetAll},
        {<<"restoreAll">>, ResetAll}
    ]).

%%====================================================================
%% 8. sqlite (Real ETS-Backed DatabaseSync SQL Engine)
%%====================================================================

sqlite_exports() ->
    DbCtor = make_sqlite_db_ctor(),
    ?H:make_module([
        {<<"DatabaseSync">>, DbCtor},
        {<<"StatementSync">>, ?H:ctor(<<"StatementSync">>, fun(This, _) -> This end, undefined)},
        {<<"constants">>, ?H:new_obj([
            {<<"SQLITE_CHANGESET_OMIT">>, 0},
            {<<"SQLITE_CHANGESET_REPLACE">>, 1},
            {<<"SQLITE_CHANGESET_ABORT">>, 2}
        ])}
    ]).

sqlite_use_nif() ->
    case ?H:pt_get(sqlite_nif_avail) of
        true -> true;
        false -> false;
        undefined ->
            Avail = case ?H:nif_loaded() of
                true ->
                    try tsbeam_nif:sqlite_available()
                    catch _:_ -> false
                    end;
                false -> false
            end,
            ?H:pt_put(sqlite_nif_avail, Avail),
            Avail
    end.

sqlite_stmt_fast(Self) ->
    case erlang:get({sqlite_stmt_fast, Self}) of
        {OpenFlag, StmtRef} ->
            {OpenFlag, StmtRef};
        undefined ->
            {OpenFlag, StmtRef, _Sql} = ?H:obj_state_get(sqlite_nif_stmt, Self),
            erlang:put({sqlite_stmt_fast, Self}, {OpenFlag, StmtRef}),
            {OpenFlag, StmtRef}
    end.

sqlite_stmt_proto() ->
    case ?H:pt_get(proto_sqlite_stmt) of
        undefined ->
            Ctor = ?H:ctor(<<"StatementSync">>, fun(This, _Args) -> This end, undefined),
            ?H:method(Ctor, <<"run">>, fun(Self, Args) ->
                {OpenFlag, StmtRef} = sqlite_stmt_fast(Self),
                case atomics:get(OpenFlag, 1) of
                    1 ->
                        Params = build_nif_sql_params(Args),
                        case tsbeam_nif:sqlite_run(StmtRef, Params) of
                            {ok, Changes, LastId} ->
                                tsbeam_js:new_object([{<<"changes">>, Changes}, {<<"lastInsertRowid">>, LastId}]);
                            {error, Msg} ->
                                ?H:throw_error(<<"Error">>, Msg)
                        end;
                    _ ->
                        ?H:throw_error(<<"Error">>, <<"database is not open">>)
                end
            end),
            ?H:method(Ctor, <<"get">>, fun(Self, Args) ->
                {OpenFlag, StmtRef} = sqlite_stmt_fast(Self),
                case atomics:get(OpenFlag, 1) of
                    1 ->
                        Params = build_nif_sql_params(Args),
                        case tsbeam_nif:sqlite_get(StmtRef, Params) of
                            {ok, undefined} -> undefined;
                            {ok, Pairs} -> row_to_js_obj_fast(Pairs);
                            {error, Msg} -> ?H:throw_error(<<"Error">>, Msg)
                        end;
                    _ ->
                        ?H:throw_error(<<"Error">>, <<"database is not open">>)
                end
            end),
            ?H:method(Ctor, <<"all">>, fun(Self, Args) ->
                {OpenFlag, StmtRef} = sqlite_stmt_fast(Self),
                case atomics:get(OpenFlag, 1) of
                    1 ->
                        Params = build_nif_sql_params(Args),
                        case tsbeam_nif:sqlite_all(StmtRef, Params) of
                            {ok, Rows} -> ?H:list_to_arr([row_to_js_obj_fast(R) || R <- Rows]);
                            {error, Msg} -> ?H:throw_error(<<"Error">>, Msg)
                        end;
                    _ ->
                        ?H:throw_error(<<"Error">>, <<"database is not open">>)
                end
            end),
            ?H:method(Ctor, <<"iterate">>, fun(Self, Args) ->
                {OpenFlag, StmtRef} = sqlite_stmt_fast(Self),
                case atomics:get(OpenFlag, 1) of
                    1 ->
                        Params = build_nif_sql_params(Args),
                        case tsbeam_nif:sqlite_all(StmtRef, Params) of
                            {ok, Rows} ->
                                Items = [row_to_js_obj_fast(R) || R <- Rows],
                                StateRef = ?H:state_new(Items),
                                Iter = ?H:new_obj(),
                                ?H:set(Iter, <<"next">>, ?H:fn(fun(_, _) ->
                                    case ?H:state_get(StateRef, []) of
                                        [H | T] ->
                                            ?H:state_put(StateRef, T),
                                            ?H:new_obj([{<<"value">>, H}, {<<"done">>, false}]);
                                        [] ->
                                            ?H:new_obj([{<<"value">>, undefined}, {<<"done">>, true}])
                                    end
                                end, <<"next">>, 0)),
                                ?H:set(Iter, ?SYM_ITERATOR, ?H:fn(fun(IterSelf, _) -> IterSelf end, <<"[Symbol.iterator]">>, 0)),
                                Iter;
                            {error, Msg} ->
                                ?H:throw_error(<<"Error">>, Msg)
                        end;
                    _ ->
                        ?H:throw_error(<<"Error">>, <<"database is not open">>)
                end
            end),
            ?H:class_getter(Ctor, <<"expandedSQL">>, fun(Self, _) ->
                {_OpenFlag, StmtRef, Sql} = ?H:obj_state_get(sqlite_nif_stmt, Self),
                case tsbeam_nif:sqlite_expanded_sql(StmtRef) of
                    {ok, Exp} -> Exp;
                    _ -> Sql
                end
            end),
            Proto = ?H:get(Ctor, <<"prototype">>),
            ?H:pt_put(proto_sqlite_stmt, Proto),
            Proto;
        Cached ->
            Cached
    end.

row_to_js_obj_fast(Pairs) ->
    case has_blob_val(Pairs) of
        false -> tsbeam_js:new_object(Pairs);
        true -> tsbeam_js:new_object([{K, sql_val_to_js(V)} || {K, V} <- Pairs])
    end.

has_blob_val([]) -> false;
has_blob_val([{_, {blob, _}} | _]) -> true;
has_blob_val([{_, undefined} | _]) -> true;
has_blob_val([_ | T]) -> has_blob_val(T).

build_nif_sql_params([]) ->
    [];
build_nif_sql_params([A] = L) when is_integer(A); is_binary(A); is_float(A); A =:= null ->
    L;
build_nif_sql_params([A, B] = L) when (is_integer(A) orelse is_binary(A) orelse is_float(A) orelse A =:= null),
                                      (is_integer(B) orelse is_binary(B) orelse is_float(B) orelse B =:= null) ->
    L;
build_nif_sql_params([A, B, C] = L) when (is_integer(A) orelse is_binary(A) orelse is_float(A) orelse A =:= null),
                                         (is_integer(B) orelse is_binary(B) orelse is_float(B) orelse B =:= null),
                                         (is_integer(C) orelse is_binary(C) orelse is_float(C) orelse C =:= null) ->
    L;
build_nif_sql_params([{ts_obj, _} = Obj]) ->
    case ?H:is_buffer(Obj) of
        true -> [js_val_to_sql(Obj)];
        false ->
            {named, [{K, js_val_to_sql(?H:get(Obj, K))} || K <- ?H:obj_keys(Obj)]}
    end;
build_nif_sql_params(Args) ->
    [js_val_to_sql(A) || A <- Args].

make_sqlite_db_ctor() ->
    Cls = ?H:ctor(<<"DatabaseSync">>, fun(This, Args) ->
        Loc = ?H:to_bin(?H:arg(Args, 0, <<":memory:">>)),
        Opts = ?H:arg(Args, 1, ?H:new_obj()),
        OpenNow = case ?H:get(Opts, <<"open">>) of
            false -> false;
            _ -> true
        end,
        ReadOnly = case ?H:get(Opts, <<"readOnly">>) of
            true -> true;
            _ -> false
        end,
        OpenFlag = atomics:new(1, [{signed, false}]),
        DbState = #{
            location => Loc,
            read_only => ReadOnly,
            is_open => false,
            open_flag => OpenFlag,
            nif_db => undefined,
            tables => #{},
            tx_backup => undefined
        },
        ?H:obj_state_put(sqlite_db, This, DbState),
        case OpenNow of
            true -> sqlite_open(This);
            false -> ok
        end,
        This
    end, undefined),

    ?H:class_getter(Cls, <<"isOpen">>, fun(This, _) ->
        maps:get(is_open, ?H:obj_state_get(sqlite_db, This, #{is_open => false}), false)
    end),

    ?H:method(Cls, <<"location">>, fun(This, _) ->
        Loc = maps:get(location, ?H:obj_state_get(sqlite_db, This, #{location => <<":memory:">>})),
        case Loc of
            <<":memory:">> -> null;
            _ -> Loc
        end
    end),

    ?H:method(Cls, <<"open">>, fun(This, _) ->
        sqlite_open(This),
        undefined
    end),

    ?H:method(Cls, <<"close">>, fun(This, _) ->
        St = ?H:obj_state_get(sqlite_db, This),
        atomics:put(maps:get(open_flag, St), 1, 0),
        case maps:get(nif_db, St, undefined) of
            undefined ->
                sqlite_persist(St),
                ?H:obj_state_put(sqlite_db, This, St#{is_open => false});
            DbRef ->
                _ = tsbeam_nif:sqlite_close(DbRef),
                ?H:obj_state_put(sqlite_db, This, St#{is_open => false, nif_db => undefined})
        end,
        undefined
    end),

    ?H:method(Cls, <<"exec">>, fun(This, Args) ->
        St = ensure_sqlite_open(This),
        Sql = ?H:to_bin(?H:arg(Args, 0, <<>>)),
        case maps:get(nif_db, St, undefined) of
            undefined ->
                Stmts = split_sql_statements(Sql),
                lists:foreach(fun(S) ->
                    case string:trim(S) of
                        <<>> -> ok;
                        Trimmed -> _ = sqlite_exec_one(This, Trimmed, [])
                    end
                end, Stmts);
            DbRef ->
                case tsbeam_nif:sqlite_exec(DbRef, Sql) of
                    ok -> ok;
                    {error, Msg} -> ?H:throw_error(<<"Error">>, Msg)
                end
        end,
        undefined
    end),

    ?H:method(Cls, <<"prepare">>, fun(This, Args) ->
        St = ensure_sqlite_open(This),
        Sql = ?H:to_bin(?H:arg(Args, 0, <<>>)),
        case maps:get(nif_db, St, undefined) of
            undefined ->
                make_sqlite_stmt(This, Sql);
            DbRef ->
                case tsbeam_nif:sqlite_prepare(DbRef, Sql) of
                    {ok, StmtRef} ->
                        OpenFlag = maps:get(open_flag, St),
                        StmtObj = ?H:new_obj_proto(sqlite_stmt_proto(), [{<<"sourceSQL">>, Sql}]),
                        ?H:obj_state_put(sqlite_nif_stmt, StmtObj, {OpenFlag, StmtRef, Sql}),
                        erlang:put({sqlite_stmt_fast, StmtObj}, {OpenFlag, StmtRef}),
                        StmtObj;
                    {error, Msg} ->
                        ?H:throw_error(<<"Error">>, Msg)
                end
        end
    end),

    Cls.

sqlite_open(DbObj) ->
    St = ?H:obj_state_get(sqlite_db, DbObj),
    Loc = maps:get(location, St),
    ReadOnly = maps:get(read_only, St, false),
    OpenFlag = maps:get(open_flag, St),
    case sqlite_use_nif() of
        true ->
            case tsbeam_nif:sqlite_open(Loc, ReadOnly) of
                {ok, DbRef} ->
                    atomics:put(OpenFlag, 1, 1),
                    ?H:obj_state_put(sqlite_db, DbObj, St#{is_open => true, nif_db => DbRef});
                {error, Msg} ->
                    ?H:throw_error(<<"Error">>, Msg)
            end;
        false ->
            Tables = case Loc of
                <<":memory:">> -> maps:get(tables, St, #{});
                _ ->
                    case file:read_file(Loc) of
                        {ok, Bin} ->
                            try binary_to_term(Bin) of
                                {tsbeam_sqlite_v1, T} when is_map(T) -> T;
                                _ -> #{}
                            catch _:_ -> #{}
                            end;
                        {error, _} -> #{}
                    end
            end,
            atomics:put(OpenFlag, 1, 1),
            ?H:obj_state_put(sqlite_db, DbObj, St#{is_open => true, tables => Tables})
    end.

sqlite_persist(#{location := <<":memory:">>}) -> ok;
sqlite_persist(#{location := Loc, tables := Tables}) ->
    _ = file:write_file(Loc, term_to_binary({tsbeam_sqlite_v1, Tables})),
    ok.

ensure_sqlite_open(DbObj) ->
    case ?H:obj_state_get(sqlite_db, DbObj) of
        #{is_open := true} = St -> St;
        _ -> ?H:throw_error(<<"Error">>, <<"database is not open">>)
    end.

make_sqlite_stmt(DbObj, Sql) ->
    Stmt = ?H:new_obj([
        {<<"sourceSQL">>, Sql},
        {<<"expandedSQL">>, Sql}
    ]),
    ?H:set(Stmt, <<"run">>, ?H:fn(fun(_, Args) ->
        ensure_sqlite_open(DbObj),
        Res = sqlite_exec_one(DbObj, Sql, Args),
        Changes = maps:get(changes, Res, 0),
        LastId = maps:get(last_rowid, Res, 0),
        ?H:new_obj([{<<"changes">>, Changes}, {<<"lastInsertRowid">>, LastId}])
    end, <<"run">>, 0)),
    ?H:set(Stmt, <<"get">>, ?H:fn(fun(_, Args) ->
        ensure_sqlite_open(DbObj),
        Res = sqlite_exec_one(DbObj, Sql, Args),
        case maps:get(rows, Res, []) of
            [First | _] -> row_to_js_obj(First);
            [] -> undefined
        end
    end, <<"get">>, 0)),
    ?H:set(Stmt, <<"all">>, ?H:fn(fun(_, Args) ->
        ensure_sqlite_open(DbObj),
        Res = sqlite_exec_one(DbObj, Sql, Args),
        ?H:list_to_arr([row_to_js_obj(R) || R <- maps:get(rows, Res, [])])
    end, <<"all">>, 0)),
    ?H:set(Stmt, <<"iterate">>, ?H:fn(fun(_, Args) ->
        ensure_sqlite_open(DbObj),
        Res = sqlite_exec_one(DbObj, Sql, Args),
        Items = [row_to_js_obj(R) || R <- maps:get(rows, Res, [])],
        StateRef = ?H:state_new(Items),
        Iter = ?H:new_obj(),
        ?H:set(Iter, <<"next">>, ?H:fn(fun(_, _) ->
            case ?H:state_get(StateRef, []) of
                [H | T] ->
                    ?H:state_put(StateRef, T),
                    ?H:new_obj([{<<"value">>, H}, {<<"done">>, false}]);
                [] ->
                    ?H:new_obj([{<<"value">>, undefined}, {<<"done">>, true}])
            end
        end, <<"next">>, 0)),
        ?H:set(Iter, ?SYM_ITERATOR, ?H:fn(fun(Self, _) -> Self end, <<"[Symbol.iterator]">>, 0)),
        Iter
    end, <<"iterate">>, 0)),
    Stmt.

row_to_js_obj(Pairs) ->
    ?H:new_obj([{K, sql_val_to_js(V)} || {K, V} <- Pairs]).

sql_val_to_js(null) -> null;
sql_val_to_js(undefined) -> null;
sql_val_to_js({blob, B}) -> ?H:from_bytes(B);
sql_val_to_js(V) -> V.

js_val_to_sql(undefined) -> null;
js_val_to_sql(null) -> null;
js_val_to_sql(true) -> 1;
js_val_to_sql(false) -> 0;
js_val_to_sql(N) when is_integer(N); is_float(N) -> N;
js_val_to_sql(B) when is_binary(B) -> B;
js_val_to_sql({ts_bigint, I}) -> I;
js_val_to_sql(Other) ->
    case ?H:is_buffer(Other) of
        true -> {blob, tsbeam_node_buffer:get_bytes(Other)};
        false -> ?H:to_bin(Other)
    end.

%% Split SQL script into individual statements respecting string literals
split_sql_statements(Bin) ->
    split_sql_loop(Bin, false, <<>>, []).

split_sql_loop(<<>>, _InStr, Cur, Acc) ->
    lists:reverse([Cur | Acc]);
split_sql_loop(<<$', $', Rest/binary>>, true, Cur, Acc) ->
    split_sql_loop(Rest, true, <<Cur/binary, $', $'>>, Acc);
split_sql_loop(<<$', Rest/binary>>, InStr, Cur, Acc) ->
    split_sql_loop(Rest, not InStr, <<Cur/binary, $'>>, Acc);
split_sql_loop(<<$;, Rest/binary>>, false, Cur, Acc) ->
    split_sql_loop(Rest, false, <<>>, [Cur | Acc]);
split_sql_loop(<<C, Rest/binary>>, InStr, Cur, Acc) ->
    split_sql_loop(Rest, InStr, <<Cur/binary, C>>, Acc).

%% SQL Lexer
sql_tokenize(Bin) ->
    sql_tok(Bin, []).

sql_tok(<<>>, Acc) -> lists:reverse([eof | Acc]);
sql_tok(<<C, Rest/binary>>, Acc) when C =:= $\s; C =:= $\t; C =:= $\n; C =:= $\r ->
    sql_tok(Rest, Acc);
sql_tok(<<"--", Rest/binary>>, Acc) ->
    sql_tok(skip_line_comment(Rest), Acc);
sql_tok(<<$', Rest/binary>>, Acc) ->
    {S, Tail} = read_sql_str(Rest, $', <<>>),
    sql_tok(Tail, [{str, S} | Acc]);
sql_tok(<<$", Rest/binary>>, Acc) ->
    {S, Tail} = read_sql_str(Rest, $", <<>>),
    sql_tok(Tail, [{ident, S} | Acc]);
sql_tok(<<$`, Rest/binary>>, Acc) ->
    {S, Tail} = read_sql_str(Rest, $`, <<>>),
    sql_tok(Tail, [{ident, S} | Acc]);
sql_tok(<<"<=", Rest/binary>>, Acc) -> sql_tok(Rest, [{op, <<"<=">>} | Acc]);
sql_tok(<<">=", Rest/binary>>, Acc) -> sql_tok(Rest, [{op, <<">=">>} | Acc]);
sql_tok(<<"<>", Rest/binary>>, Acc) -> sql_tok(Rest, [{op, <<"!=">>} | Acc]);
sql_tok(<<"!=", Rest/binary>>, Acc) -> sql_tok(Rest, [{op, <<"!=">>} | Acc]);
sql_tok(<<"||", Rest/binary>>, Acc) -> sql_tok(Rest, [{op, <<"||">>} | Acc]);
sql_tok(<<$?, Rest/binary>>, Acc) ->
    {Digits, Tail} = take_while_bin(Rest, fun(C) -> C >= $0 andalso C =< $9 end),
    Tok = case Digits of
        <<>> -> {param_pos, next};
        _ -> {param_pos, binary_to_integer(Digits)}
    end,
    sql_tok(Tail, [Tok | Acc]);
sql_tok(<<P, Rest/binary>>, Acc) when P =:= $:; P =:= $$; P =:= $@ ->
    {Name, Tail} = take_while_bin(Rest, fun(C) ->
        (C >= $a andalso C =< $z) orelse (C >= $A andalso C =< $Z) orelse
        (C >= $0 andalso C =< $9) orelse C =:= $_
    end),
    sql_tok(Tail, [{param_named, <<P>>, Name} | Acc]);
sql_tok(<<C, Rest/binary>>, Acc) when C >= $0, C =< $9 ->
    {Num, Tail} = read_js_num(<<C, Rest/binary>>),
    sql_tok(Tail, [{num, Num} | Acc]);
sql_tok(<<C, Rest/binary>>, Acc) when
    (C >= $a andalso C =< $z); (C >= $A andalso C =< $Z); C =:= $_ ->
    {Word, Tail} = take_while_bin(<<C, Rest/binary>>, fun(X) ->
        (X >= $a andalso X =< $z) orelse (X >= $A andalso X =< $Z) orelse
        (X >= $0 andalso X =< $9) orelse X =:= $_
    end),
    sql_tok(Tail, [{word, string:uppercase(Word), Word} | Acc]);
sql_tok(<<C, Rest/binary>>, Acc) ->
    sql_tok(Rest, [{punc, <<C>>} | Acc]).

read_sql_str(<<>>, _Q, Acc) -> {Acc, <<>>};
read_sql_str(<<Q, Q, Rest/binary>>, Q, Acc) -> read_sql_str(Rest, Q, <<Acc/binary, Q>>);
read_sql_str(<<Q, Rest/binary>>, Q, Acc) -> {Acc, Rest};
read_sql_str(<<C, Rest/binary>>, Q, Acc) -> read_sql_str(Rest, Q, <<Acc/binary, C>>).

%% Execute single SQL statement
sqlite_exec_one(DbObj, SqlBin, RawParams) ->
    Toks = sql_tokenize(SqlBin),
    BindCtx = build_sql_bind_ctx(RawParams),
    case Toks of
        [{word, <<"CREATE">>, _}, {word, <<"TABLE">>, _} | Rest] ->
            exec_create_table(DbObj, Rest);
        [{word, <<"CREATE">>, _} | _] ->
            %% CREATE [UNIQUE] INDEX ...
            #{changes => 0, last_rowid => 0, rows => []};
        [{word, <<"DROP">>, _}, {word, <<"TABLE">>, _} | Rest] ->
            exec_drop_table(DbObj, Rest);
        [{word, <<"ALTER">>, _}, {word, <<"TABLE">>, _} | Rest] ->
            exec_alter_table(DbObj, Rest);
        [{word, <<"INSERT">>, _} | Rest] ->
            exec_insert(DbObj, Rest, BindCtx);
        [{word, <<"SELECT">>, _} | Rest] ->
            exec_select(DbObj, Rest, BindCtx);
        [{word, <<"UPDATE">>, _} | Rest] ->
            exec_update(DbObj, Rest, BindCtx);
        [{word, <<"DELETE">>, _} | Rest] ->
            exec_delete(DbObj, Rest, BindCtx);
        [{word, <<"BEGIN">>, _} | _] ->
            St = ?H:obj_state_get(sqlite_db, DbObj),
            ?H:obj_state_put(sqlite_db, DbObj, St#{tx_backup => maps:get(tables, St)}),
            #{changes => 0, last_rowid => 0, rows => []};
        [{word, <<"COMMIT">>, _} | _] ->
            St = ?H:obj_state_get(sqlite_db, DbObj),
            St2 = St#{tx_backup => undefined},
            ?H:obj_state_put(sqlite_db, DbObj, St2),
            sqlite_persist(St2),
            #{changes => 0, last_rowid => 0, rows => []};
        [{word, <<"ROLLBACK">>, _} | _] ->
            St = ?H:obj_state_get(sqlite_db, DbObj),
            Tables = case maps:get(tx_backup, St, undefined) of
                undefined -> maps:get(tables, St);
                Backup -> Backup
            end,
            ?H:obj_state_put(sqlite_db, DbObj, St#{tables => Tables, tx_backup => undefined}),
            #{changes => 0, last_rowid => 0, rows => []};
        [{word, <<"PRAGMA">>, _} | _] ->
            #{changes => 0, last_rowid => 0, rows => []};
        [eof] ->
            #{changes => 0, last_rowid => 0, rows => []};
        _ ->
            ?H:throw_error(<<"Error">>, <<"SQLite syntax error: ", SqlBin/binary>>)
    end.

build_sql_bind_ctx([{ts_obj, _} = Obj]) ->
    case ?H:is_buffer(Obj) of
        true -> #{pos => [js_val_to_sql(Obj)], named => #{}};
        false ->
            Map = lists:foldl(fun(K, Acc) ->
                V = js_val_to_sql(?H:get(Obj, K)),
                Acc#{K => V}
            end, #{}, ?H:obj_keys(Obj)),
            #{pos => [], named => Map}
    end;
build_sql_bind_ctx(Args) ->
    #{pos => [js_val_to_sql(A) || A <- Args], named => #{}}.

sql_tok_name({word, _, Orig}) -> Orig;
sql_tok_name({ident, Name}) -> Name;
sql_tok_name({str, Name}) -> Name.

exec_create_table(DbObj, Toks0) ->
    {IfNotExists, Toks1} = case Toks0 of
        [{word, <<"IF">>, _}, {word, <<"NOT">>, _}, {word, <<"EXISTS">>, _} | T] -> {true, T};
        _ -> {false, Toks0}
    end,
    [NameTok, {punc, <<"(">>} | Rest] = Toks1,
    TableName = string:lowercase(sql_tok_name(NameTok)),
    ColDefs = parse_col_defs(Rest, []),
    St = ?H:obj_state_get(sqlite_db, DbObj),
    Tables = maps:get(tables, St),
    case maps:is_key(TableName, Tables) of
        true when IfNotExists ->
            #{changes => 0, last_rowid => 0, rows => []};
        true ->
            ?H:throw_error(<<"Error">>, <<"table ", TableName/binary, " already exists">>);
        false ->
            Tbl = #{
                name => TableName,
                columns => ColDefs,
                rows => [],
                next_rowid => 1
            },
            St2 = St#{tables => Tables#{TableName => Tbl}},
            ?H:obj_state_put(sqlite_db, DbObj, St2),
            sqlite_persist(St2),
            #{changes => 0, last_rowid => 0, rows => []}
    end.

parse_col_defs([{punc, <<")">>} | _], Acc) -> lists:reverse(Acc);
parse_col_defs([eof | _], Acc) -> lists:reverse(Acc);
parse_col_defs([{word, W, _} | Rest], Acc) when
    W =:= <<"PRIMARY">>; W =:= <<"UNIQUE">>; W =:= <<"FOREIGN">>;
    W =:= <<"CHECK">>; W =:= <<"CONSTRAINT">> ->
    %% Skip table-level constraint until comma or closing paren
    Rest2 = skip_until_comma_or_rparen(Rest, 0),
    parse_col_defs(Rest2, Acc);
parse_col_defs([ColTok | Rest], Acc) ->
    ColName = sql_tok_name(ColTok),
    {Def, Rest2} = parse_col_constraints(Rest, #{name => ColName, pk => false, autoinc => false, not_null => false, default => null, unique => false}),
    parse_col_defs(Rest2, [Def | Acc]).

parse_col_constraints([{punc, <<",">>} | Rest], Def) -> {Def, Rest};
parse_col_constraints([{punc, <<")">>} | _] = Rest, Def) -> {Def, Rest};
parse_col_constraints([eof | _] = Rest, Def) -> {Def, Rest};
parse_col_constraints([{word, <<"PRIMARY">>, _}, {word, <<"KEY">>, _} | Rest], Def) ->
    parse_col_constraints(Rest, Def#{pk => true});
parse_col_constraints([{word, <<"AUTOINCREMENT">>, _} | Rest], Def) ->
    parse_col_constraints(Rest, Def#{autoinc => true});
parse_col_constraints([{word, <<"NOT">>, _}, {word, <<"NULL">>, _} | Rest], Def) ->
    parse_col_constraints(Rest, Def#{not_null => true});
parse_col_constraints([{word, <<"UNIQUE">>, _} | Rest], Def) ->
    parse_col_constraints(Rest, Def#{unique => true});
parse_col_constraints([{word, <<"DEFAULT">>, _}, ValTok | Rest], Def) ->
    Val = case ValTok of
        {num, N} -> N;
        {str, S} -> S;
        {word, <<"NULL">>, _} -> null;
        {word, <<"TRUE">>, _} -> 1;
        {word, <<"FALSE">>, _} -> 0;
        _ -> null
    end,
    parse_col_constraints(Rest, Def#{default => Val});
parse_col_constraints([{punc, <<"(">>} | Rest], Def) ->
    Rest2 = skip_balanced_parens(Rest, 1),
    parse_col_constraints(Rest2, Def);
parse_col_constraints([_ | Rest], Def) ->
    parse_col_constraints(Rest, Def).

skip_until_comma_or_rparen([{punc, <<",">>} | Rest], 0) -> Rest;
skip_until_comma_or_rparen([{punc, <<")">>} | _] = Rest, 0) -> Rest;
skip_until_comma_or_rparen([eof | _] = Rest, _) -> Rest;
skip_until_comma_or_rparen([{punc, <<"(">>} | Rest], D) -> skip_until_comma_or_rparen(Rest, D + 1);
skip_until_comma_or_rparen([{punc, <<")">>} | Rest], D) -> skip_until_comma_or_rparen(Rest, D - 1);
skip_until_comma_or_rparen([_ | Rest], D) -> skip_until_comma_or_rparen(Rest, D).

skip_balanced_parens(Rest, 0) -> Rest;
skip_balanced_parens([eof | _] = Rest, _) -> Rest;
skip_balanced_parens([{punc, <<"(">>} | Rest], D) -> skip_balanced_parens(Rest, D + 1);
skip_balanced_parens([{punc, <<")">>} | Rest], D) -> skip_balanced_parens(Rest, D - 1);
skip_balanced_parens([_ | Rest], D) -> skip_balanced_parens(Rest, D).

exec_drop_table(DbObj, Toks0) ->
    {IfExists, Toks1} = case Toks0 of
        [{word, <<"IF">>, _}, {word, <<"EXISTS">>, _} | T] -> {true, T};
        _ -> {false, Toks0}
    end,
    [NameTok | _] = Toks1,
    TableName = string:lowercase(sql_tok_name(NameTok)),
    St = ?H:obj_state_get(sqlite_db, DbObj),
    Tables = maps:get(tables, St),
    case maps:is_key(TableName, Tables) of
        false when IfExists -> #{changes => 0, last_rowid => 0, rows => []};
        false -> ?H:throw_error(<<"Error">>, <<"no such table: ", TableName/binary>>);
        true ->
            St2 = St#{tables => maps:remove(TableName, Tables)},
            ?H:obj_state_put(sqlite_db, DbObj, St2),
            sqlite_persist(St2),
            #{changes => 0, last_rowid => 0, rows => []}
    end.

exec_alter_table(DbObj, [NameTok, {word, <<"ADD">>, _} | Rest0]) ->
    TableName = string:lowercase(sql_tok_name(NameTok)),
    Rest1 = case Rest0 of
        [{word, <<"COLUMN">>, _} | T] -> T;
        _ -> Rest0
    end,
    [ColTok | Rest2] = Rest1,
    ColName = sql_tok_name(ColTok),
    {Def, _} = parse_col_constraints(Rest2, #{name => ColName, pk => false, autoinc => false, not_null => false, default => null, unique => false}),
    St = ?H:obj_state_get(sqlite_db, DbObj),
    Tables = maps:get(tables, St),
    Tbl = get_table_or_throw(Tables, TableName),
    DefaultVal = maps:get(default, Def, null),
    Cols2 = maps:get(columns, Tbl) ++ [Def],
    Rows2 = [R#{ColName => DefaultVal} || R <- maps:get(rows, Tbl)],
    St2 = St#{tables => Tables#{TableName => Tbl#{columns => Cols2, rows => Rows2}}},
    ?H:obj_state_put(sqlite_db, DbObj, St2),
    sqlite_persist(St2),
    #{changes => 0, last_rowid => 0, rows => []}.

exec_insert(DbObj, Toks0, BindCtx) ->
    {ConflictMode, Toks1} = case Toks0 of
        [{word, <<"OR">>, _}, {word, <<"REPLACE">>, _}, {word, <<"INTO">>, _} | T] -> {replace, T};
        [{word, <<"OR">>, _}, {word, <<"IGNORE">>, _}, {word, <<"INTO">>, _} | T] -> {ignore, T};
        [{word, <<"INTO">>, _} | T] -> {abort, T};
        _ -> {abort, Toks0}
    end,
    [NameTok | Rest1] = Toks1,
    TableName = string:lowercase(sql_tok_name(NameTok)),
    St = ?H:obj_state_get(sqlite_db, DbObj),
    Tables = maps:get(tables, St),
    Tbl = get_table_or_throw(Tables, TableName),
    ColDefs = maps:get(columns, Tbl),
    AllColNames = [maps:get(name, C) || C <- ColDefs],
    {TargetCols, Rest2} = case Rest1 of
        [{punc, <<"(">>} | T2] -> parse_ident_list(T2, []);
        _ -> {AllColNames, Rest1}
    end,
    [{word, <<"VALUES">>, _} | Rest3] = Rest2,
    {ValTuples, Rest4} = parse_value_tuples(Rest3, []),
    Returning = case Rest4 of
        [{word, <<"RETURNING">>, _} | RetRest] -> parse_select_cols(RetRest);
        _ -> none
    end,
    {RowsOut, NextIdOut, Changes, RetRows, _BindIdx} = lists:foldl(fun(ExprList, {CurRows, CurId, ChAcc, RetAcc, BIdx}) ->
        {Vals, BIdx2} = eval_sql_expr_list(ExprList, #{}, BindCtx, BIdx),
        RowInit = lists:foldl(fun(CD, M) ->
            M#{maps:get(name, CD) => maps:get(default, CD, null)}
        end, #{}, ColDefs),
        RowWithVals = lists:foldl(fun({CN, V}, M) -> M#{CN => V} end, RowInit, lists:zip(TargetCols, Vals)),
        %% Handle PK auto-assignment if integer PK is null
        {RowFinal, RowId} = assign_pk_and_rowid(RowWithVals, ColDefs, CurId),
        {CurRows2, Ch2, Accepted} = apply_insert_row(CurRows, RowFinal, ColDefs, ConflictMode),
        RetAcc2 = case {Accepted, Returning} of
            {true, none} -> RetAcc;
            {true, SelCols} -> RetAcc ++ [project_row(RowFinal, ColDefs, SelCols, BindCtx)];
            {false, _} -> RetAcc
        end,
        {CurRows2, max(CurId + 1, RowId + 1), ChAcc + Ch2, RetAcc2, BIdx2}
    end, {maps:get(rows, Tbl), maps:get(next_rowid, Tbl), 0, [], 1}, ValTuples),
    St2 = St#{tables => Tables#{TableName => Tbl#{rows => RowsOut, next_rowid => NextIdOut}}},
    ?H:obj_state_put(sqlite_db, DbObj, St2),
    sqlite_persist(St2),
    #{changes => Changes, last_rowid => NextIdOut - 1, rows => RetRows}.

assign_pk_and_rowid(Row, ColDefs, NextId) ->
    case [maps:get(name, C) || C <- ColDefs, maps:get(pk, C, false)] of
        [PkCol] ->
            case maps:get(PkCol, Row, null) of
                null ->
                    {Row#{PkCol => NextId, '__rowid__' => NextId}, NextId};
                I when is_integer(I) ->
                    {Row#{'__rowid__' => I}, I};
                _ ->
                    {Row#{'__rowid__' => NextId}, NextId}
            end;
        _ ->
            {Row#{'__rowid__' => NextId}, NextId}
    end.

apply_insert_row(Rows, NewRow, ColDefs, ConflictMode) ->
    UniqueCols = [maps:get(name, C) || C <- ColDefs, maps:get(pk, C, false) orelse maps:get(unique, C, false)],
    HasConflict = fun(Existing) ->
        lists:any(fun(Col) ->
            NV = maps:get(Col, NewRow, null),
            EV = maps:get(Col, Existing, null),
            NV =/= null andalso NV =:= EV
        end, UniqueCols)
    end,
    case lists:any(HasConflict, Rows) of
        false ->
            {Rows ++ [NewRow], 1, true};
        true ->
            case ConflictMode of
                ignore -> {Rows, 0, false};
                replace ->
                    Filtered = [R || R <- Rows, not HasConflict(R)],
                    {Filtered ++ [NewRow], 1, true};
                abort ->
                    ?H:throw_error(<<"Error">>, <<"UNIQUE constraint failed">>)
            end
    end.

parse_ident_list([{punc, <<")">>} | Rest], Acc) ->
    {lists:reverse(Acc), Rest};
parse_ident_list([Tok | Rest], Acc) ->
    Rest2 = case Rest of [{punc, <<",">>} | T] -> T; _ -> Rest end,
    parse_ident_list(Rest2, [sql_tok_name(Tok) | Acc]).

parse_value_tuples([{punc, <<"(">>} | Rest], Acc) ->
    {Exprs, Rest2} = parse_sql_expr_tuple(Rest, []),
    case Rest2 of
        [{punc, <<",">>} | Tail] -> parse_value_tuples(Tail, [Exprs | Acc]);
        _ -> {lists:reverse([Exprs | Acc]), Rest2}
    end;
parse_value_tuples(Rest, Acc) ->
    {lists:reverse(Acc), Rest}.

parse_sql_expr_tuple([{punc, <<")">>} | Rest], Acc) ->
    {lists:reverse(Acc), Rest};
parse_sql_expr_tuple(Toks, Acc) ->
    {Expr, Rest} = parse_sql_expr(Toks),
    case Rest of
        [{punc, <<",">>} | Tail] -> parse_sql_expr_tuple(Tail, [Expr | Acc]);
        [{punc, <<")">>} | Tail] -> {lists:reverse([Expr | Acc]), Tail}
    end.

%% SELECT execution
exec_select(DbObj, Toks0, BindCtx) ->
    {Distinct, Toks1} = case Toks0 of
        [{word, <<"DISTINCT">>, _} | T] -> {true, T};
        _ -> {false, Toks0}
    end,
    {SelCols, Rest1} = parse_select_cols_until_from(Toks1),
    St = ?H:obj_state_get(sqlite_db, DbObj),
    Tables = maps:get(tables, St),
    case Rest1 of
        [{word, <<"FROM">>, _} | FromRest] ->
            {BaseRows, ColDefs, Rest2} = eval_from_and_joins(FromRest, Tables, BindCtx),
            {WhereExpr, Rest3} = case Rest2 of
                [{word, <<"WHERE">>, _} | WR] -> parse_sql_expr(WR);
                _ -> {undefined, Rest2}
            end,
            {FilteredRows, _} = filter_where(BaseRows, WhereExpr, BindCtx, 1),
            {GroupCols, Rest4} = case Rest3 of
                [{word, <<"GROUP">>, _}, {word, <<"BY">>, _} | GR] -> parse_col_ref_list(GR, []);
                _ -> {[], Rest3}
            end,
            {OrderSpecs, Rest5} = case Rest4 of
                [{word, <<"ORDER">>, _}, {word, <<"BY">>, _} | OR] -> parse_order_by(OR, []);
                _ -> {[], Rest4}
            end,
            WhereParamCount = case WhereExpr of undefined -> 0; _ -> count_pos_params(WhereExpr) end,
            {Limit, Offset} = parse_limit_offset(Rest5, BindCtx, WhereParamCount + 1),
            IsAgg = GroupCols =/= [] orelse has_aggregate(SelCols),
            OutRows0 = case IsAgg of
                true -> eval_grouped_select(FilteredRows, GroupCols, SelCols, BindCtx);
                false ->
                    Ordered = apply_order_by(FilteredRows, OrderSpecs, BindCtx),
                    [project_row(R, ColDefs, SelCols, BindCtx) || R <- Ordered]
            end,
            OutRows1 = case IsAgg of
                true -> apply_order_by_projected(OutRows0, OrderSpecs);
                false -> OutRows0
            end,
            OutRows2 = case Distinct of
                true -> dedup_list(OutRows1);
                false -> OutRows1
            end,
            OutRows3 = apply_limit_offset(OutRows2, Limit, Offset),
            #{changes => 0, last_rowid => 0, rows => OutRows3};
        _ ->
            %% SELECT without FROM (e.g. SELECT 1 + 1 AS two)
            Row = project_row(#{}, [], SelCols, BindCtx),
            #{changes => 0, last_rowid => 0, rows => [Row]}
    end.

parse_select_cols_until_from(Toks) ->
    parse_select_cols_loop(Toks, []).

parse_select_cols(Toks) ->
    {Cols, _} = parse_select_cols_loop(Toks, []),
    Cols.

parse_select_cols_loop([eof | _] = T, Acc) -> {lists:reverse(Acc), T};
parse_select_cols_loop([{word, <<"FROM">>, _} | _] = T, Acc) -> {lists:reverse(Acc), T};
parse_select_cols_loop([{punc, <<"*">>} | Rest], Acc) ->
    Rest2 = case Rest of [{punc, <<",">>} | T] -> T; _ -> Rest end,
    parse_select_cols_loop(Rest2, [star | Acc]);
parse_select_cols_loop(Toks, Acc) ->
    {Expr, Rest1} = parse_sql_expr(Toks),
    {Alias, Rest2} = case Rest1 of
        [{word, <<"AS">>, _}, ATok | T] -> {sql_tok_name(ATok), T};
        [{word, W, Orig} | T] when W =/= <<"FROM">>, W =/= <<"WHERE">>, W =/= <<"ORDER">>, W =/= <<"GROUP">>, W =/= <<"LIMIT">> ->
            {Orig, T};
        _ -> {undefined, Rest1}
    end,
    Rest3 = case Rest2 of [{punc, <<",">>} | T2] -> T2; _ -> Rest2 end,
    parse_select_cols_loop(Rest3, [{sel_expr, Expr, Alias} | Acc]).

eval_from_and_joins([TblTok | Rest0], Tables, BindCtx) ->
    TName = string:lowercase(sql_tok_name(TblTok)),
    Tbl = get_table_or_throw(Tables, TName),
    {Alias, Rest1} = parse_opt_alias(Rest0, TName),
    Rows0 = [qualify_row(R, Alias) || R <- maps:get(rows, Tbl)],
    eval_joins_loop(Rest1, Rows0, maps:get(columns, Tbl), Tables, BindCtx).

eval_joins_loop(Toks, Rows, ColDefs, Tables, BindCtx) ->
    case Toks of
        [{word, <<"INNER">>, _}, {word, <<"JOIN">>, _} | R] ->
            do_join(inner, R, Rows, ColDefs, Tables, BindCtx);
        [{word, <<"LEFT">>, _}, {word, <<"OUTER">>, _}, {word, <<"JOIN">>, _} | R] ->
            do_join(left, R, Rows, ColDefs, Tables, BindCtx);
        [{word, <<"LEFT">>, _}, {word, <<"JOIN">>, _} | R] ->
            do_join(left, R, Rows, ColDefs, Tables, BindCtx);
        [{word, <<"JOIN">>, _} | R] ->
            do_join(inner, R, Rows, ColDefs, Tables, BindCtx);
        _ ->
            {Rows, ColDefs, Toks}
    end.

do_join(Kind, [TblTok | Rest0], LeftRows, LeftCols, Tables, BindCtx) ->
    TName = string:lowercase(sql_tok_name(TblTok)),
    Tbl = get_table_or_throw(Tables, TName),
    {Alias, Rest1} = parse_opt_alias(Rest0, TName),
    RightCols = maps:get(columns, Tbl),
    RightRows = [qualify_row(R, Alias) || R <- maps:get(rows, Tbl)],
    {OnExpr, Rest2} = case Rest1 of
        [{word, <<"ON">>, _} | OR] -> parse_sql_expr(OR);
        _ -> {{lit, 1}, Rest1}
    end,
    Joined = lists:flatmap(fun(LR) ->
        Matches = lists:filtermap(fun(RR) ->
            Merged = maps:merge(LR, RR),
            {Val, _} = eval_sql_expr(OnExpr, Merged, BindCtx, 1),
            case sql_truthy(Val) of
                true -> {true, Merged};
                false -> false
            end
        end, RightRows),
        case {Matches, Kind} of
            {[], left} ->
                NullRight = lists:foldl(fun(CD, M) ->
                    CN = maps:get(name, CD),
                    M#{CN => null, <<Alias/binary, ".", CN/binary>> => null}
                end, #{}, RightCols),
                [maps:merge(NullRight, LR)];
            _ -> Matches
        end
    end, LeftRows),
    eval_joins_loop(Rest2, Joined, LeftCols ++ RightCols, Tables, BindCtx).

parse_opt_alias([{word, <<"AS">>, _}, ATok | Rest], _Def) ->
    {string:lowercase(sql_tok_name(ATok)), Rest};
parse_opt_alias([{word, W, Orig} | Rest], _Def) when
    W =/= <<"WHERE">>, W =/= <<"ORDER">>, W =/= <<"GROUP">>, W =/= <<"LIMIT">>,
    W =/= <<"JOIN">>, W =/= <<"INNER">>, W =/= <<"LEFT">>, W =/= <<"ON">>, W =/= <<"SET">> ->
    {string:lowercase(Orig), Rest};
parse_opt_alias(Rest, Def) ->
    {Def, Rest}.

qualify_row(Row, Alias) ->
    maps:fold(fun
        ('__rowid__', V, Acc) -> Acc#{'__rowid__' => V};
        (K, V, Acc) -> Acc#{K => V, <<Alias/binary, ".", K/binary>> => V}
    end, #{}, Row).

filter_where(Rows, undefined, _BindCtx, BIdx) -> {Rows, BIdx};
filter_where(Rows, WhereExpr, BindCtx, BIdx) ->
    Filtered = lists:filter(fun(R) ->
        {Val, _} = eval_sql_expr(WhereExpr, R, BindCtx, BIdx),
        sql_truthy(Val)
    end, Rows),
    {Filtered, BIdx}.

has_aggregate(SelCols) ->
    lists:any(fun
        ({sel_expr, E, _}) -> expr_has_agg(E);
        (_) -> false
    end, SelCols).

expr_has_agg({call, FnName, _}) ->
    lists:member(string:uppercase(FnName), [<<"COUNT">>, <<"SUM">>, <<"AVG">>, <<"MIN">>, <<"MAX">>]);
expr_has_agg({binop, _, L, R}) -> expr_has_agg(L) orelse expr_has_agg(R);
expr_has_agg(_) -> false.

eval_grouped_select(Rows, [], SelCols, BindCtx) ->
    [eval_agg_row(Rows, SelCols, BindCtx)];
eval_grouped_select(Rows, GroupCols, SelCols, BindCtx) ->
    Groups = lists:foldl(fun(R, Acc) ->
        Key = [maps:get(C, R, null) || C <- GroupCols],
        Prev = maps:get(Key, Acc, []),
        Acc#{Key => Prev ++ [R]}
    end, #{}, Rows),
    [eval_agg_row(GRows, SelCols, BindCtx) || {_, GRows} <- maps:to_list(Groups)].

eval_agg_row(GRows, SelCols, BindCtx) ->
    RepRow = case GRows of [H | _] -> H; [] -> #{} end,
    lists:map(fun({sel_expr, Expr, Alias}) ->
        ColLabel = case Alias of
            undefined -> expr_label(Expr);
            A -> A
        end,
        Val = eval_agg_expr(Expr, GRows, RepRow, BindCtx),
        {ColLabel, Val}
    end, SelCols).

eval_agg_expr({call, FnName, Args}, GRows, _RepRow, BindCtx) ->
    Up = string:uppercase(FnName),
    case Up of
        <<"COUNT">> ->
            case Args of
                [star] -> length(GRows);
                [ArgE] ->
                    length([1 || R <- GRows, element(1, eval_sql_expr(ArgE, R, BindCtx, 1)) =/= null])
            end;
        <<"SUM">> ->
            [ArgE] = Args,
            Vals = [V || R <- GRows, begin {V, _} = eval_sql_expr(ArgE, R, BindCtx, 1), is_number(V) end],
            case Vals of [] -> null; _ -> lists:sum(Vals) end;
        <<"AVG">> ->
            [ArgE] = Args,
            Vals = [V || R <- GRows, begin {V, _} = eval_sql_expr(ArgE, R, BindCtx, 1), is_number(V) end],
            case Vals of [] -> null; _ -> lists:sum(Vals) / length(Vals) end;
        <<"MIN">> ->
            [ArgE] = Args,
            Vals = [V || R <- GRows, begin {V, _} = eval_sql_expr(ArgE, R, BindCtx, 1), V =/= null end],
            case Vals of [] -> null; _ -> lists:min(Vals) end;
        <<"MAX">> ->
            [ArgE] = Args,
            Vals = [V || R <- GRows, begin {V, _} = eval_sql_expr(ArgE, R, BindCtx, 1), V =/= null end],
            case Vals of [] -> null; _ -> lists:max(Vals) end;
        _ ->
            {V, _} = eval_sql_expr({call, FnName, Args}, _RepRow, BindCtx, 1),
            V
    end;
eval_agg_expr(Expr, _GRows, RepRow, BindCtx) ->
    {V, _} = eval_sql_expr(Expr, RepRow, BindCtx, 1),
    V.

project_row(Row, ColDefs, SelCols, BindCtx) ->
    lists:flatmap(fun
        (star) ->
            [{maps:get(name, CD), maps:get(maps:get(name, CD), Row, null)} || CD <- ColDefs];
        ({sel_expr, Expr, Alias}) ->
            Label = case Alias of undefined -> expr_label(Expr); A -> A end,
            {Val, _} = eval_sql_expr(Expr, Row, BindCtx, 1),
            [{Label, Val}]
    end, SelCols).

expr_label({col, Name}) ->
    case binary:split(Name, <<".">>) of
        [_, Short] -> Short;
        [Only] -> Only
    end;
expr_label({call, Name, [star]}) -> <<Name/binary, "(*)">>;
expr_label({call, Name, _}) -> <<Name/binary, "()">>;
expr_label(_) -> <<"expr">>.

parse_col_ref_list([Tok | Rest], Acc) ->
    Col = sql_tok_name(Tok),
    case Rest of
        [{punc, <<",">>} | Tail] -> parse_col_ref_list(Tail, [Col | Acc]);
        _ -> {lists:reverse([Col | Acc]), Rest}
    end.

parse_order_by(Toks, Acc) ->
    {Expr, Rest1} = parse_sql_expr(Toks),
    {Dir, Rest2} = case Rest1 of
        [{word, <<"DESC">>, _} | T] -> {desc, T};
        [{word, <<"ASC">>, _} | T] -> {asc, T};
        _ -> {asc, Rest1}
    end,
    case Rest2 of
        [{punc, <<",">>} | Tail] -> parse_order_by(Tail, [{Expr, Dir} | Acc]);
        _ -> {lists:reverse([{Expr, Dir} | Acc]), Rest2}
    end.

parse_limit_offset(Toks, BindCtx, BIdx0) ->
    case Toks of
        [{word, <<"LIMIT">>, _} | Rest1] ->
            {LimE, Rest2} = parse_sql_expr(Rest1),
            {LimV, BIdx1} = eval_sql_expr(LimE, #{}, BindCtx, BIdx0),
            OffV = case Rest2 of
                [{word, <<"OFFSET">>, _} | Rest3] ->
                    {OE, _} = parse_sql_expr(Rest3),
                    element(1, eval_sql_expr(OE, #{}, BindCtx, BIdx1));
                _ -> 0
            end,
            {LimV, OffV};
        _ ->
            {none, 0}
    end.

apply_order_by(Rows, [], _BindCtx) -> Rows;
apply_order_by(Rows, Specs, BindCtx) ->
    lists:sort(fun(A, B) -> compare_rows(A, B, Specs, BindCtx) end, Rows).

compare_rows(_A, _B, [], _BindCtx) -> true;
compare_rows(A, B, [{Expr, Dir} | Rest], BindCtx) ->
    {VA, _} = eval_sql_expr(Expr, A, BindCtx, 1),
    {VB, _} = eval_sql_expr(Expr, B, BindCtx, 1),
    case sql_cmp(VA, VB) of
        0 -> compare_rows(A, B, Rest, BindCtx);
        C when Dir =:= asc -> C < 0;
        C when Dir =:= desc -> C > 0
    end.

apply_order_by_projected(Rows, []) -> Rows;
apply_order_by_projected(Rows, Specs) ->
    lists:sort(fun(A, B) ->
        MA = maps:from_list(A),
        MB = maps:from_list(B),
        compare_rows(MA, MB, Specs, #{pos => [], named => #{}})
    end, Rows).

apply_limit_offset(Rows, none, 0) -> Rows;
apply_limit_offset(Rows, Lim, Off) ->
    Skipped = case Off > 0 andalso Off < length(Rows) of
        true -> lists:nthtail(Off, Rows);
        false when Off >= length(Rows) -> [];
        false -> Rows
    end,
    case Lim of
        none -> Skipped;
        N when is_integer(N), N >= 0 -> lists:sublist(Skipped, N);
        _ -> Skipped
    end.

dedup_list(List) ->
    dedup_list(List, #{}, []).

dedup_list([], _Seen, Acc) -> lists:reverse(Acc);
dedup_list([H | T], Seen, Acc) ->
    case maps:is_key(H, Seen) of
        true -> dedup_list(T, Seen, Acc);
        false -> dedup_list(T, Seen#{H => true}, [H | Acc])
    end.

%% UPDATE & DELETE
exec_update(DbObj, [NameTok, {word, <<"SET">>, _} | Rest0], BindCtx) ->
    TableName = string:lowercase(sql_tok_name(NameTok)),
    {Assigns, Rest1} = parse_set_clause(Rest0, []),
    {WhereExpr, _} = case Rest1 of
        [{word, <<"WHERE">>, _} | WR] -> parse_sql_expr(WR);
        _ -> {undefined, Rest1}
    end,
    St = ?H:obj_state_get(sqlite_db, DbObj),
    Tables = maps:get(tables, St),
    Tbl = get_table_or_throw(Tables, TableName),
    SetParamCount = count_pos_params_assigns(Assigns),
    {NewRows, Changes} = lists:foldl(fun(Row, {RAcc, ChAcc}) ->
        Matches = case WhereExpr of
            undefined -> true;
            _ -> sql_truthy(element(1, eval_sql_expr(WhereExpr, Row, BindCtx, SetParamCount + 1)))
        end,
        case Matches of
            false -> {RAcc ++ [Row], ChAcc};
            true ->
                {UpdatedRow, _} = lists:foldl(fun({Col, Expr}, {RCur, BIdx}) ->
                    {Val, BIdx2} = eval_sql_expr(Expr, RCur, BindCtx, BIdx),
                    {RCur#{Col => Val}, BIdx2}
                end, {Row, 1}, Assigns),
                {RAcc ++ [UpdatedRow], ChAcc + 1}
        end
    end, {[], 0}, maps:get(rows, Tbl)),
    St2 = St#{tables => Tables#{TableName => Tbl#{rows => NewRows}}},
    ?H:obj_state_put(sqlite_db, DbObj, St2),
    sqlite_persist(St2),
    #{changes => Changes, last_rowid => 0, rows => []}.

parse_set_clause([ColTok, {punc, <<"=">>} | Rest], Acc) ->
    Col = sql_tok_name(ColTok),
    {Expr, Rest2} = parse_sql_expr(Rest),
    case Rest2 of
        [{punc, <<",">>} | Tail] -> parse_set_clause(Tail, [{Col, Expr} | Acc]);
        _ -> {lists:reverse([{Col, Expr} | Acc]), Rest2}
    end.

count_pos_params_assigns(Assigns) ->
    lists:sum([count_pos_params(E) || {_, E} <- Assigns]).

count_pos_params({param_pos, next}) -> 1;
count_pos_params({binop, _, L, R}) -> count_pos_params(L) + count_pos_params(R);
count_pos_params({unop, _, E}) -> count_pos_params(E);
count_pos_params({call, _, Args}) -> lists:sum([count_pos_params(A) || A <- Args]);
count_pos_params({case_expr, Base, Branches, ElseE}) ->
    (case Base of undefined -> 0; _ -> count_pos_params(Base) end) +
    lists:sum([count_pos_params(W) + count_pos_params(T) || {W, T} <- Branches]) +
    (case ElseE of undefined -> 0; _ -> count_pos_params(ElseE) end);
count_pos_params(_) -> 0.

exec_delete(DbObj, [{word, <<"FROM">>, _}, NameTok | Rest0], BindCtx) ->
    TableName = string:lowercase(sql_tok_name(NameTok)),
    {WhereExpr, _} = case Rest0 of
        [{word, <<"WHERE">>, _} | WR] -> parse_sql_expr(WR);
        _ -> {undefined, Rest0}
    end,
    St = ?H:obj_state_get(sqlite_db, DbObj),
    Tables = maps:get(tables, St),
    Tbl = get_table_or_throw(Tables, TableName),
    OldRows = maps:get(rows, Tbl),
    Kept = lists:filter(fun(Row) ->
        case WhereExpr of
            undefined -> false;
            _ -> not sql_truthy(element(1, eval_sql_expr(WhereExpr, Row, BindCtx, 1)))
        end
    end, OldRows),
    Changes = length(OldRows) - length(Kept),
    St2 = St#{tables => Tables#{TableName => Tbl#{rows => Kept}}},
    ?H:obj_state_put(sqlite_db, DbObj, St2),
    sqlite_persist(St2),
    #{changes => Changes, last_rowid => 0, rows => []}.

get_table_or_throw(Tables, Name) ->
    case maps:find(Name, Tables) of
        {ok, T} -> T;
        error -> ?H:throw_error(<<"Error">>, <<"no such table: ", Name/binary>>)
    end.

%% SQL Expression Parser & Evaluator
parse_sql_expr(Toks) -> parse_sql_or(Toks).

parse_sql_or(Toks) ->
    {L, R} = parse_sql_and(Toks),
    parse_sql_or_loop(L, R).

parse_sql_or_loop(L, [{word, <<"OR">>, _} | T]) ->
    {R, Rest} = parse_sql_and(T),
    parse_sql_or_loop({binop, 'or', L, R}, Rest);
parse_sql_or_loop(L, Rest) -> {L, Rest}.

parse_sql_and(Toks) ->
    {L, R} = parse_sql_not(Toks),
    parse_sql_and_loop(L, R).

parse_sql_and_loop(L, [{word, <<"AND">>, _} | T]) ->
    {R, Rest} = parse_sql_not(T),
    parse_sql_and_loop({binop, 'and', L, R}, Rest);
parse_sql_and_loop(L, Rest) -> {L, Rest}.

parse_sql_not([{word, <<"NOT">>, _} | T]) ->
    {E, Rest} = parse_sql_not(T),
    {{unop, 'not', E}, Rest};
parse_sql_not(Toks) ->
    parse_sql_cmp(Toks).

parse_sql_cmp(Toks) ->
    {L, Rest} = parse_sql_add(Toks),
    case Rest of
        [{word, <<"IS">>, _}, {word, <<"NOT">>, _}, {word, <<"NULL">>, _} | T] ->
            {{unop, is_not_null, L}, T};
        [{word, <<"IS">>, _}, {word, <<"NULL">>, _} | T] ->
            {{unop, is_null, L}, T};
        [{word, <<"LIKE">>, _} | T] ->
            {R, Rest2} = parse_sql_add(T),
            {{binop, like, L, R}, Rest2};
        [{word, <<"NOT">>, _}, {word, <<"LIKE">>, _} | T] ->
            {R, Rest2} = parse_sql_add(T),
            {{unop, 'not', {binop, like, L, R}}, Rest2};
        [{word, <<"IN">>, _}, {punc, <<"(">>} | T] ->
            {Items, Rest2} = parse_sql_expr_tuple(T, []),
            {{in_list, L, Items}, Rest2};
        [{word, <<"BETWEEN">>, _} | T] ->
            {Lo, [{word, <<"AND">>, _} | T2]} = parse_sql_add(T),
            {Hi, Rest2} = parse_sql_add(T2),
            {{between, L, Lo, Hi}, Rest2};
        [{punc, <<"=">>} | T] ->
            {R, Rest2} = parse_sql_add(T),
            {{binop, eq, L, R}, Rest2};
        [{op, <<"!=">>} | T] ->
            {R, Rest2} = parse_sql_add(T),
            {{binop, neq, L, R}, Rest2};
        [{punc, <<"<">>} | T] ->
            {R, Rest2} = parse_sql_add(T),
            {{binop, lt, L, R}, Rest2};
        [{punc, <<">">>} | T] ->
            {R, Rest2} = parse_sql_add(T),
            {{binop, gt, L, R}, Rest2};
        [{op, <<"<=">>} | T] ->
            {R, Rest2} = parse_sql_add(T),
            {{binop, lte, L, R}, Rest2};
        [{op, <<">=">>} | T] ->
            {R, Rest2} = parse_sql_add(T),
            {{binop, gte, L, R}, Rest2};
        _ ->
            {L, Rest}
    end.

parse_sql_add(Toks) ->
    {L, R} = parse_sql_mul(Toks),
    parse_sql_add_loop(L, R).

parse_sql_add_loop(L, [{punc, <<"+">>} | T]) ->
    {R, Rest} = parse_sql_mul(T),
    parse_sql_add_loop({binop, add, L, R}, Rest);
parse_sql_add_loop(L, [{punc, <<"-">>} | T]) ->
    {R, Rest} = parse_sql_mul(T),
    parse_sql_add_loop({binop, sub, L, R}, Rest);
parse_sql_add_loop(L, [{op, <<"||">>} | T]) ->
    {R, Rest} = parse_sql_mul(T),
    parse_sql_add_loop({binop, concat, L, R}, Rest);
parse_sql_add_loop(L, Rest) -> {L, Rest}.

parse_sql_mul(Toks) ->
    {L, R} = parse_sql_primary(Toks),
    parse_sql_mul_loop(L, R).

parse_sql_mul_loop(L, [{punc, <<"*">>} | T]) ->
    {R, Rest} = parse_sql_primary(T),
    parse_sql_mul_loop({binop, mul, L, R}, Rest);
parse_sql_mul_loop(L, [{punc, <<"/">>} | T]) ->
    {R, Rest} = parse_sql_primary(T),
    parse_sql_mul_loop({binop, div_op, L, R}, Rest);
parse_sql_mul_loop(L, Rest) -> {L, Rest}.

parse_sql_primary([{num, N} | Rest]) -> {{lit, N}, Rest};
parse_sql_primary([{str, S} | Rest]) -> {{lit, S}, Rest};
parse_sql_primary([{punc, <<"-">>}, {num, N} | Rest]) -> {{lit, -N}, Rest};
parse_sql_primary([{word, <<"CASE">>, _} | Rest]) ->
    {BaseExpr, Rest1} = case Rest of
        [{word, <<"WHEN">>, _} | _] -> {undefined, Rest};
        _ -> parse_sql_expr(Rest)
    end,
    {Branches, ElseExpr, Rest2} = parse_sql_case_branches(Rest1, []),
    {{case_expr, BaseExpr, Branches, ElseExpr}, Rest2};
parse_sql_primary([{word, <<"NULL">>, _} | Rest]) -> {{lit, null}, Rest};
parse_sql_primary([{word, <<"TRUE">>, _} | Rest]) -> {{lit, 1}, Rest};
parse_sql_primary([{word, <<"FALSE">>, _} | Rest]) -> {{lit, 0}, Rest};
parse_sql_primary([{param_pos, Idx} | Rest]) -> {{param_pos, Idx}, Rest};
parse_sql_primary([{param_named, Prefix, Name} | Rest]) -> {{param_named, Prefix, Name}, Rest};
parse_sql_primary([{punc, <<"(">>} | Rest]) ->
    {E, [{punc, <<")">>} | Rest2]} = parse_sql_expr(Rest),
    {E, Rest2};
parse_sql_primary([{word, _, Name}, {punc, <<"(">>}, {punc, <<"*">>}, {punc, <<")">>} | Rest]) ->
    {{call, Name, [star]}, Rest};
parse_sql_primary([{word, _, Name}, {punc, <<"(">>} | Rest]) ->
    {Args, Rest2} = parse_sql_expr_tuple(Rest, []),
    {{call, Name, Args}, Rest2};
parse_sql_primary([Tok, {punc, <<".">>}, ColTok | Rest]) ->
    T = string:lowercase(sql_tok_name(Tok)),
    C = sql_tok_name(ColTok),
    {{col, <<T/binary, ".", C/binary>>}, Rest};
parse_sql_primary([Tok | Rest]) ->
    {{col, sql_tok_name(Tok)}, Rest}.

parse_sql_case_branches([{word, <<"WHEN">>, _} | Rest], Acc) ->
    {WhenE, [{word, <<"THEN">>, _} | Rest1]} = parse_sql_expr(Rest),
    {ThenE, Rest2} = parse_sql_expr(Rest1),
    parse_sql_case_branches(Rest2, [{WhenE, ThenE} | Acc]);
parse_sql_case_branches([{word, <<"ELSE">>, _} | Rest], Acc) ->
    {ElseE, [{word, <<"END">>, _} | Rest1]} = parse_sql_expr(Rest),
    {lists:reverse(Acc), ElseE, Rest1};
parse_sql_case_branches([{word, <<"END">>, _} | Rest], Acc) ->
    {lists:reverse(Acc), undefined, Rest}.

eval_sql_expr_list([], _Row, _BindCtx, BIdx) -> {[], BIdx};
eval_sql_expr_list([E | Rest], Row, BindCtx, BIdx) ->
    {V, BIdx2} = eval_sql_expr(E, Row, BindCtx, BIdx),
    {RestV, BIdx3} = eval_sql_expr_list(Rest, Row, BindCtx, BIdx2),
    {[V | RestV], BIdx3}.

eval_sql_expr({lit, V}, _Row, _Bind, BIdx) -> {V, BIdx};
eval_sql_expr({param_pos, next}, _Row, #{pos := Pos}, BIdx) ->
    Val = case BIdx =< length(Pos) of true -> lists:nth(BIdx, Pos); false -> null end,
    {Val, BIdx + 1};
eval_sql_expr({param_pos, Idx}, _Row, #{pos := Pos}, BIdx) ->
    Val = case Idx >= 1 andalso Idx =< length(Pos) of true -> lists:nth(Idx, Pos); false -> null end,
    {Val, BIdx};
eval_sql_expr({param_named, Prefix, Name}, _Row, #{named := Named}, BIdx) ->
    Prefixed = <<Prefix/binary, Name/binary>>,
    Val = case maps:find(Prefixed, Named) of
        {ok, V} -> V;
        error -> maps:get(Name, Named, null)
    end,
    {Val, BIdx};
eval_sql_expr({col, Name}, Row, _Bind, BIdx) ->
    Val = case maps:find(Name, Row) of
        {ok, V} -> V;
        error ->
            %% Case-insensitive column fallback
            Lower = string:lowercase(Name),
            case [V || {K, V} <- maps:to_list(Row), is_binary(K), string:lowercase(K) =:= Lower] of
                [First | _] -> First;
                [] -> null
            end
    end,
    {Val, BIdx};
eval_sql_expr({unop, 'not', E}, Row, Bind, BIdx) ->
    {V, B2} = eval_sql_expr(E, Row, Bind, BIdx),
    {case sql_truthy(V) of true -> 0; false -> 1 end, B2};
eval_sql_expr({unop, is_null, E}, Row, Bind, BIdx) ->
    {V, B2} = eval_sql_expr(E, Row, Bind, BIdx),
    {case V =:= null of true -> 1; false -> 0 end, B2};
eval_sql_expr({unop, is_not_null, E}, Row, Bind, BIdx) ->
    {V, B2} = eval_sql_expr(E, Row, Bind, BIdx),
    {case V =/= null of true -> 1; false -> 0 end, B2};
eval_sql_expr({in_list, E, Items}, Row, Bind, BIdx) ->
    {V, B1} = eval_sql_expr(E, Row, Bind, BIdx),
    {Vals, B2} = eval_sql_expr_list(Items, Row, Bind, B1),
    {case lists:any(fun(X) -> sql_eq(V, X) end, Vals) of true -> 1; false -> 0 end, B2};
eval_sql_expr({between, E, Lo, Hi}, Row, Bind, BIdx) ->
    {V, B1} = eval_sql_expr(E, Row, Bind, BIdx),
    {LV, B2} = eval_sql_expr(Lo, Row, Bind, B1),
    {HV, B3} = eval_sql_expr(Hi, Row, Bind, B2),
    Res = case V =:= null of
        true -> 0;
        false -> case sql_cmp(V, LV) >= 0 andalso sql_cmp(V, HV) =< 0 of true -> 1; false -> 0 end
    end,
    {Res, B3};
eval_sql_expr({binop, 'and', L, R}, Row, Bind, BIdx) ->
    {LV, B1} = eval_sql_expr(L, Row, Bind, BIdx),
    {RV, B2} = eval_sql_expr(R, Row, Bind, B1),
    {case sql_truthy(LV) andalso sql_truthy(RV) of true -> 1; false -> 0 end, B2};
eval_sql_expr({binop, 'or', L, R}, Row, Bind, BIdx) ->
    {LV, B1} = eval_sql_expr(L, Row, Bind, BIdx),
    {RV, B2} = eval_sql_expr(R, Row, Bind, B1),
    {case sql_truthy(LV) orelse sql_truthy(RV) of true -> 1; false -> 0 end, B2};
eval_sql_expr({binop, Op, L, R}, Row, Bind, BIdx) ->
    {LV, B1} = eval_sql_expr(L, Row, Bind, BIdx),
    {RV, B2} = eval_sql_expr(R, Row, Bind, B1),
    Res = case Op of
        eq -> bool_to_sql(LV =/= null andalso RV =/= null andalso sql_eq(LV, RV));
        neq -> bool_to_sql(LV =/= null andalso RV =/= null andalso not sql_eq(LV, RV));
        lt -> bool_to_sql(LV =/= null andalso RV =/= null andalso sql_cmp(LV, RV) < 0);
        lte -> bool_to_sql(LV =/= null andalso RV =/= null andalso sql_cmp(LV, RV) =< 0);
        gt -> bool_to_sql(LV =/= null andalso RV =/= null andalso sql_cmp(LV, RV) > 0);
        gte -> bool_to_sql(LV =/= null andalso RV =/= null andalso sql_cmp(LV, RV) >= 0);
        like -> bool_to_sql(is_binary(LV) andalso is_binary(RV) andalso sql_like(LV, RV));
        add -> if is_number(LV), is_number(RV) -> LV + RV; true -> null end;
        sub -> if is_number(LV), is_number(RV) -> LV - RV; true -> null end;
        mul -> if is_number(LV), is_number(RV) -> LV * RV; true -> null end;
        div_op -> if is_number(LV), is_number(RV), RV /= 0 -> LV / RV; true -> null end;
        concat ->
            case LV =:= null orelse RV =:= null of
                true -> null;
                false -> <<(?H:to_bin(LV))/binary, (?H:to_bin(RV))/binary>>
            end
    end,
    {Res, B2};
eval_sql_expr({case_expr, BaseExpr, Branches, ElseExpr}, Row, Bind, BIdx0) ->
    {BaseVal, BIdx1} = case BaseExpr of
        undefined -> {undefined, BIdx0};
        _ -> eval_sql_expr(BaseExpr, Row, Bind, BIdx0)
    end,
    eval_sql_case_branches(BaseExpr =/= undefined, BaseVal, Branches, ElseExpr, Row, Bind, BIdx1);
eval_sql_expr({call, FnName, Args}, Row, Bind, BIdx) ->
    {Vals, B2} = eval_sql_expr_list(Args, Row, Bind, BIdx),
    Res = case {string:uppercase(FnName), Vals} of
        {<<"LOWER">>, [B]} when is_binary(B) -> string:lowercase(B);
        {<<"UPPER">>, [B]} when is_binary(B) -> string:uppercase(B);
        {<<"LENGTH">>, [B]} when is_binary(B) -> string:length(B);
        {<<"ABS">>, [N]} when is_number(N) -> abs(N);
        {<<"COALESCE">>, Vs} ->
            case [V || V <- Vs, V =/= null] of
                [First | _] -> First;
                [] -> null
            end;
        _ -> null
    end,
    {Res, B2}.

eval_sql_case_branches(_HasBase, _BaseVal, [], undefined, _Row, _Bind, BIdx) ->
    {null, BIdx};
eval_sql_case_branches(_HasBase, _BaseVal, [], ElseExpr, Row, Bind, BIdx) ->
    eval_sql_expr(ElseExpr, Row, Bind, BIdx);
eval_sql_case_branches(HasBase, BaseVal, [{WhenE, ThenE} | Rest], ElseExpr, Row, Bind, BIdx0) ->
    {WV, BIdx1} = eval_sql_expr(WhenE, Row, Bind, BIdx0),
    Matched = case HasBase of
        true -> BaseVal =/= null andalso WV =/= null andalso sql_eq(BaseVal, WV);
        false -> sql_truthy(WV)
    end,
    case Matched of
        true ->
            {TV, BIdx2} = eval_sql_expr(ThenE, Row, Bind, BIdx1),
            %% Advance BIdx past any remaining positional params in untaken branches
            Skip = lists:sum([count_pos_params(W) + count_pos_params(T) || {W, T} <- Rest]) +
                   (case ElseExpr of undefined -> 0; _ -> count_pos_params(ElseExpr) end),
            {TV, BIdx2 + Skip};
        false ->
            SkipThen = count_pos_params(ThenE),
            eval_sql_case_branches(HasBase, BaseVal, Rest, ElseExpr, Row, Bind, BIdx1 + SkipThen)
    end.

sql_truthy(0) -> false;
sql_truthy(F) when is_float(F), F == 0 -> false;
sql_truthy(null) -> false;
sql_truthy(false) -> false;
sql_truthy(undefined) -> false;
sql_truthy(_) -> true.

bool_to_sql(true) -> 1;
bool_to_sql(false) -> 0.

sql_eq(A, B) when is_number(A), is_number(B) -> A == B;
sql_eq(A, B) -> A =:= B.

sql_cmp(null, null) -> 0;
sql_cmp(null, _) -> -1;
sql_cmp(_, null) -> 1;
sql_cmp(A, B) when is_number(A), is_number(B) ->
    if A < B -> -1; A > B -> 1; true -> 0 end;
sql_cmp(A, B) when A < B -> -1;
sql_cmp(A, B) when A > B -> 1;
sql_cmp(_, _) -> 0.

sql_like(Str, Pattern) ->
    sql_like_match(string:lowercase(Str), string:lowercase(Pattern)).

sql_like_match(<<>>, <<>>) -> true;
sql_like_match(S, <<$%, RestP/binary>>) ->
    sql_like_match(S, RestP) orelse
        case S of
            <<_, RestS/binary>> -> sql_like_match(RestS, <<$%, RestP/binary>>);
            <<>> -> false
        end;
sql_like_match(<<_, RestS/binary>>, <<$_, RestP/binary>>) ->
    sql_like_match(RestS, RestP);
sql_like_match(<<C, RestS/binary>>, <<C, RestP/binary>>) ->
    sql_like_match(RestS, RestP);
sql_like_match(_, _) ->
    false.

%%====================================================================
%% 9. punycode
%%====================================================================

punycode_exports() ->
    UrlMod = tsbeam_node_url:exports(),
    ToAscii = ?H:get(UrlMod, <<"domainToASCII">>),
    ToUnicode = ?H:get(UrlMod, <<"domainToUnicode">>),
    Ucs2 = ?H:new_obj([
        {<<"decode">>, ?H:fn(fun(_, Args) ->
            Bin = ?H:to_bin(?H:arg(Args, 0, <<>>)),
            ?H:list_to_arr(unicode:characters_to_list(Bin, utf8))
        end, <<"decode">>, 1)},
        {<<"encode">>, ?H:fn(fun(_, Args) ->
            CPs = [?H:to_int(X, 0) || X <- ?H:arr_to_list(?H:arg(Args, 0))],
            case unicode:characters_to_binary(CPs, utf8) of
                B when is_binary(B) -> B;
                _ -> <<>>
            end
        end, <<"encode">>, 1)}
    ]),
    ?H:make_module([
        {<<"version">>, <<"2.3.1">>},
        {<<"ucs2">>, Ucs2},
        {<<"toASCII">>, ToAscii},
        {<<"toUnicode">>, ToUnicode},
        {<<"encode">>, ?H:fn(fun(_, Args) ->
            Res = ?H:call(ToAscii, undefined, Args),
            case Res of
                <<"xn--", Enc/binary>> -> Enc;
                Other -> Other
            end
        end, <<"encode">>, 1)},
        {<<"decode">>, ?H:fn(fun(_, Args) ->
            S = ?H:to_bin(?H:arg(Args, 0, <<>>)),
            ?H:call(ToUnicode, undefined, [<<"xn--", S/binary>>])
        end, <<"decode">>, 1)}
    ]).

%%====================================================================
%% 10. constants, domain, inspector, sys, trace_events, repl, wasi, sea, _http_common
%%====================================================================

constants_exports() ->
    ?H:make_module([
        %% File open flags
        {<<"O_RDONLY">>, 0},
        {<<"O_WRONLY">>, 1},
        {<<"O_RDWR">>, 2},
        {<<"O_CREAT">>, 64},
        {<<"O_EXCL">>, 128},
        {<<"O_NOCTTY">>, 256},
        {<<"O_TRUNC">>, 512},
        {<<"O_APPEND">>, 1024},
        {<<"O_NONBLOCK">>, 2048},
        {<<"O_SYNC">>, 1052672},
        %% File mode bits
        {<<"S_IFMT">>, 61440},
        {<<"S_IFREG">>, 32768},
        {<<"S_IFDIR">>, 16384},
        {<<"S_IFCHR">>, 8192},
        {<<"S_IFBLK">>, 24576},
        {<<"S_IFIFO">>, 4096},
        {<<"S_IFLNK">>, 40960},
        {<<"S_IFSOCK">>, 49152},
        {<<"S_IRWXU">>, 448},
        {<<"S_IRUSR">>, 256},
        {<<"S_IWUSR">>, 128},
        {<<"S_IXUSR">>, 64},
        {<<"S_IRWXG">>, 56},
        {<<"S_IRGRP">>, 32},
        {<<"S_IWGRP">>, 16},
        {<<"S_IXGRP">>, 8},
        {<<"S_IRWXO">>, 7},
        {<<"S_IROTH">>, 4},
        {<<"S_IWOTH">>, 2},
        {<<"S_IXOTH">>, 1},
        %% File access
        {<<"F_OK">>, 0},
        {<<"R_OK">>, 4},
        {<<"W_OK">>, 2},
        {<<"X_OK">>, 1},
        %% Signals
        {<<"SIGHUP">>, 1},
        {<<"SIGINT">>, 2},
        {<<"SIGQUIT">>, 3},
        {<<"SIGILL">>, 4},
        {<<"SIGTRAP">>, 5},
        {<<"SIGABRT">>, 6},
        {<<"SIGBUS">>, 7},
        {<<"SIGFPE">>, 8},
        {<<"SIGKILL">>, 9},
        {<<"SIGUSR1">>, 10},
        {<<"SIGSEGV">>, 11},
        {<<"SIGUSR2">>, 12},
        {<<"SIGPIPE">>, 13},
        {<<"SIGALRM">>, 14},
        {<<"SIGTERM">>, 15},
        {<<"SIGCHLD">>, 17},
        %% Common errno
        {<<"EPERM">>, 1},
        {<<"ENOENT">>, 2},
        {<<"ESRCH">>, 3},
        {<<"EINTR">>, 4},
        {<<"EIO">>, 5},
        {<<"EBADF">>, 9},
        {<<"EAGAIN">>, 11},
        {<<"ENOMEM">>, 12},
        {<<"EACCES">>, 13},
        {<<"EEXIST">>, 17},
        {<<"ENOTDIR">>, 20},
        {<<"EISDIR">>, 21},
        {<<"EINVAL">>, 22},
        {<<"EMFILE">>, 24},
        {<<"ENOSPC">>, 28},
        {<<"EPIPE">>, 32},
        {<<"EADDRINUSE">>, 98},
        {<<"ECONNRESET">>, 104},
        {<<"ETIMEDOUT">>, 110},
        {<<"ECONNREFUSED">>, 111}
    ]).

domain_exports() ->
    DomCtor = ?H:ctor(<<"Domain">>, fun(This, _) ->
        tsbeam_node_events:attach_emitter_methods(This),
        ?H:set(This, <<"members">>, ?H:list_to_arr([])),
        This
    end, undefined),
    ?H:method(DomCtor, <<"run">>, fun(This, Args) ->
        Fn = ?H:arg(Args, 0),
        RestArgs = case Args of [_ | T] -> T; [] -> [] end,
        try
            ?H:call(Fn, undefined, RestArgs)
        catch
            throw:{ts_throw, E} ->
                tsbeam_node_events:emit(This, <<"error">>, [E]),
                undefined;
            Class:Reason:Stack ->
                E = tsbeam_rt:catch_error(Class, Reason, Stack),
                tsbeam_node_events:emit(This, <<"error">>, [E]),
                undefined
        end
    end),
    ?H:method(DomCtor, <<"add">>, fun(This, Args) ->
        tsbeam_js:array_push(?H:get(This, <<"members">>), ?H:arg(Args, 0)),
        undefined
    end),
    ?H:method(DomCtor, <<"remove">>, fun(_, _) -> undefined end),
    ?H:method(DomCtor, <<"bind">>, fun(This, Args) ->
        Cb = ?H:arg(Args, 0),
        ?H:fn(fun(T, A) ->
            try ?H:call(Cb, T, A)
            catch throw:{ts_throw, E} -> tsbeam_node_events:emit(This, <<"error">>, [E]), undefined end
        end, <<"bound">>, 0)
    end),
    ?H:method(DomCtor, <<"intercept">>, fun(This, Args) ->
        Cb = ?H:arg(Args, 0),
        ?H:fn(fun(T, A) ->
            case A of
                [Err | _Rest] when Err =/= null, Err =/= undefined ->
                    tsbeam_node_events:emit(This, <<"error">>, [Err]),
                    undefined;
                [_ | Rest] -> ?H:call(Cb, T, Rest);
                [] -> ?H:call(Cb, T, [])
            end
        end, <<"intercepted">>, 0)
    end),
    ?H:method(DomCtor, <<"enter">>, fun(_, _) -> undefined end),
    ?H:method(DomCtor, <<"exit">>, fun(_, _) -> undefined end),
    ?H:make_module([
        {<<"Domain">>, DomCtor},
        {<<"create">>, ?H:fn(fun(_, _) -> ?H:construct(DomCtor, []) end, <<"create">>, 0)},
        {<<"active">>, null}
    ]).

inspector_exports() ->
    SessionCtor = ?H:ctor(<<"Session">>, fun(This, _) ->
        tsbeam_node_events:attach_emitter_methods(This),
        This
    end, undefined),
    ?H:method(SessionCtor, <<"connect">>, fun(_, _) -> undefined end),
    ?H:method(SessionCtor, <<"disconnect">>, fun(_, _) -> undefined end),
    ?H:method(SessionCtor, <<"post">>, fun(_, Args) ->
        Cb = case length(Args) >= 3 of true -> ?H:arg(Args, 2); false -> ?H:arg(Args, 1) end,
        case ?H:is_callable(Cb) of true -> ?H:call(Cb, undefined, [null, ?H:new_obj()]); false -> ok end,
        undefined
    end),
    ?H:make_module([
        {<<"Session">>, SessionCtor},
        {<<"open">>, ?H:fn(fun(_, _) -> undefined end, <<"open">>, 3)},
        {<<"close">>, ?H:fn(fun(_, _) -> undefined end, <<"close">>, 0)},
        {<<"url">>, ?H:fn(fun(_, _) -> undefined end, <<"url">>, 0)},
        {<<"waitForDebugger">>, ?H:fn(fun(_, _) -> undefined end, <<"waitForDebugger">>, 0)},
        {<<"console">>, tsbeam_node_console:console_object()}
    ]).

sys_exports() ->
    tsbeam_node_util:exports().

trace_events_exports() ->
    ?H:make_module([
        {<<"createTracing">>, ?H:fn(fun(_, Args) ->
            Opts = ?H:arg(Args, 0, ?H:new_obj()),
            Cats = ?H:arr_to_list(?H:get(Opts, <<"categories">>, ?H:list_to_arr([]))),
            CatsBin = iolist_to_binary(lists:join(<<",">>, [?H:to_bin(C) || C <- Cats])),
            Obj = ?H:new_obj([
                {<<"categories">>, CatsBin},
                {<<"enabled">>, false}
            ]),
            ?H:set(Obj, <<"enable">>, ?H:fn(fun(_, _) -> ?H:set(Obj, <<"enabled">>, true), undefined end, <<"enable">>, 0)),
            ?H:set(Obj, <<"disable">>, ?H:fn(fun(_, _) -> ?H:set(Obj, <<"enabled">>, false), undefined end, <<"disable">>, 0)),
            Obj
        end, <<"createTracing">>, 1)},
        {<<"getEnabledCategories">>, ?H:fn(fun(_, _) -> undefined end, <<"getEnabledCategories">>, 0)}
    ]).

repl_exports() ->
    SrvCtor = ?H:ctor(<<"REPLServer">>, fun(This, _) ->
        tsbeam_node_events:attach_emitter_methods(This),
        ?H:set(This, <<"context">>, ?H:new_obj()),
        This
    end, undefined),
    ?H:method(SrvCtor, <<"close">>, fun(This, _) ->
        tsbeam_node_events:emit(This, <<"exit">>, []),
        undefined
    end),
    ?H:make_module([
        {<<"REPLServer">>, SrvCtor},
        {<<"start">>, ?H:fn(fun(_, Args) -> ?H:construct(SrvCtor, Args) end, <<"start">>, 1)}
    ]).

wasi_exports() ->
    WasiCtor = ?H:ctor(<<"WASI">>, fun(This, _) ->
        ?H:set(This, <<"wasiImport">>, ?H:new_obj()),
        This
    end, undefined),
    ?H:method(WasiCtor, <<"start">>, fun(_, _) -> 0 end),
    ?H:method(WasiCtor, <<"initialize">>, fun(_, _) -> undefined end),
    ?H:make_module([
        {<<"WASI">>, WasiCtor}
    ]).

sea_exports() ->
    ?H:make_module([
        {<<"isSea">>, ?H:fn(fun(_, _) -> false end, <<"isSea">>, 0)},
        {<<"getAsset">>, ?H:fn(fun(_, _) -> ?H:throw_error(<<"Error">>, <<"Single-executable application is not active">>) end, <<"getAsset">>, 2)},
        {<<"getAssetAsBlob">>, ?H:fn(fun(_, _) -> ?H:throw_error(<<"Error">>, <<"Single-executable application is not active">>) end, <<"getAssetAsBlob">>, 2)},
        {<<"getRawAsset">>, ?H:fn(fun(_, _) -> ?H:throw_error(<<"Error">>, <<"Single-executable application is not active">>) end, <<"getRawAsset">>, 1)}
    ]).

http_common_exports() ->
    Methods = [
        <<"ACL">>, <<"BIND">>, <<"CHECKOUT">>, <<"CONNECT">>, <<"COPY">>,
        <<"DELETE">>, <<"GET">>, <<"HEAD">>, <<"LINK">>, <<"LOCK">>,
        <<"M-SEARCH">>, <<"MERGE">>, <<"MKACTIVITY">>, <<"MKCALENDAR">>,
        <<"MKCOL">>, <<"MOVE">>, <<"NOTIFY">>, <<"OPTIONS">>, <<"PATCH">>,
        <<"POST">>, <<"PROPFIND">>, <<"PROPPATCH">>, <<"PURGE">>, <<"PUT">>,
        <<"REBIND">>, <<"REPORT">>, <<"SEARCH">>, <<"SOURCE">>, <<"SUBSCRIBE">>,
        <<"TRACE">>, <<"UNBIND">>, <<"UNLINK">>, <<"UNLOCK">>, <<"UNSUBSCRIBE">>
    ],
    ?H:make_module([
        {<<"METHODS">>, ?H:list_to_arr(Methods)},
        {<<"CRLF">>, <<"\r\n">>},
        {<<"_checkIsHttpToken">>, ?H:fn(fun(_, Args) ->
            S = ?H:to_bin(?H:arg(Args, 0, <<>>)),
            byte_size(S) > 0 andalso is_valid_http_token(S)
        end, <<"_checkIsHttpToken">>, 1)},
        {<<"_checkInvalidHeaderChar">>, ?H:fn(fun(_, Args) ->
            S = ?H:to_bin(?H:arg(Args, 0, <<>>)),
            has_invalid_header_char(S)
        end, <<"_checkInvalidHeaderChar">>, 1)},
        {<<"freeParser">>, ?H:fn(fun(_, _) -> undefined end, <<"freeParser">>, 2)},
        {<<"parsers">>, ?H:new_obj()}
    ]).

is_valid_http_token(<<>>) -> true;
is_valid_http_token(<<C, Rest/binary>>) when
    (C >= $0 andalso C =< $9); (C >= $A andalso C =< $Z); (C >= $a andalso C =< $z);
    C =:= $!; C =:= $#; C =:= $$; C =:= $%; C =:= $&; C =:= $'; C =:= $*;
    C =:= $+; C =:= $-; C =:= $.; C =:= $^; C =:= $_; C =:= $`; C =:= $|; C =:= $~ ->
    is_valid_http_token(Rest);
is_valid_http_token(_) -> false.

has_invalid_header_char(<<>>) -> false;
has_invalid_header_char(<<C, _/binary>>) when (C < 32 andalso C =/= $\t) orelse C =:= 127 -> true;
has_invalid_header_char(<<_, Rest/binary>>) -> has_invalid_header_char(Rest).
