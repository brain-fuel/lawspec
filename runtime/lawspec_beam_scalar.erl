%% @doc The shared BEAM scalar domain. Exact arithmetic never uses native
%% floating-point numbers, and IEEE values keep their bits because Erlang
%% cannot represent infinity or NaN. Every target facade uses these same
%% operations and checked bridges. ref:DEC-portable-exact-arithmetic
%% ref:ieee-754 ref:DEC-explicit-machine-profile
-module(lawspec_beam_scalar).
-export([
    literal/1, literal/2,
    text_split/2,
    text_trim/1,
    text_is_unicode_whitespace/1,
    text_trim_ascii_control/1,
    blake3/1,
    blake3_keyed/2,
    blake3_derive_key/2,
    text_words/1,
    text_lines/1,
    wire/2,
    validate/3,
    convert/3,
    binary/5,
    add/4,
    subtract/4,
    multiply/4,
    divide/4,
    quotient/4,
    remainder/4,
    power/4,
    less/4,
    less_or_equal/4,
    greater/4,
    greater_or_equal/4,
    not_equal/2,
    negate/1,
    equal/2,
    compare/2,
    helper/4,
    distinct_members/1,
    ratio/2,
    decimal/2,
    exact/1,
    float_bits/2,
    float_from_ratio/4,
    float_from_native/2,
    float_to_native/1,
    float_class/1,
    float_binary/3,
    float_compare/2,
    integer_type/1,
    bounds/2,
    type/1,
    new_symbol/1
]).
-export_type([ieee/0, rational/0, decimal/0, complex/0, symbol/0]).

-opaque ieee() :: {ls_float, 32 | 64, non_neg_integer()}.
-opaque rational() :: {ls_ratio, integer(), pos_integer()}.
-opaque decimal() :: {ls_decimal, integer(), integer()}.
-opaque complex() :: {ls_complex, 32 | 64, ieee(), ieee()}.
-opaque symbol() :: {ls_symbol, term(), binary()}.

%% @doc Literal symbols are interned by the caller's context, so two uses of
%% one literal agree without sharing identities between independent runs.
%% ref:DEC-portable-exact-arithmetic
literal(Value) -> literal(Value, make_ref()).

literal(#{<<"type">> := T} = Value, Context) ->
    case T of
        <<"Bool">> ->
            maps:get(<<"value">>, Value);
        <<"Decimal">> ->
            decimal(
                integer_field(<<"coefficient">>, Value),
                integer_field(<<"exponent">>, Value)
            );
        <<"Rational">> ->
            ratio(
                integer_field(<<"numerator">>, Value),
                integer_field(<<"denominator">>, Value)
            );
        <<"Float32">> ->
            float_bits(32, hex(maps:get(<<"bits">>, Value)));
        <<"Float64">> ->
            float_bits(64, hex(maps:get(<<"bits">>, Value)));
        <<"Complex64">> ->
            {ls_complex, 32, literal(maps:get(<<"real">>, Value), Context),
                literal(maps:get(<<"imaginary">>, Value), Context)};
        <<"Complex128">> ->
            {ls_complex, 64, literal(maps:get(<<"real">>, Value), Context),
                literal(maps:get(<<"imaginary">>, Value), Context)};
        <<"Text">> ->
            text(maps:get(<<"units">>, Value));
        <<"Bytes">> ->
            list_to_binary(checked_units(T, maps:get(<<"units">>, Value)));
        <<"CodePointText">> ->
            {ls_raw, T, checked_units(T, maps:get(<<"units">>, Value))};
        <<"Utf16Text">> ->
            {ls_raw, T, checked_units(T, maps:get(<<"units">>, Value))};
        <<"Char">> ->
            unit(T, maps:get(<<"value">>, Value));
        <<"CodePoint">> ->
            unit(T, maps:get(<<"value">>, Value));
        <<"CodeUnit16">> ->
            unit(T, maps:get(<<"value">>, Value));
        <<"Unit">> ->
            ls_unit;
        <<"Null">> ->
            ls_null;
        <<"Undefined">> ->
            ls_undefined;
        <<"Symbol">> ->
            {ls_symbol, {Context, maps:get(<<"id">>, Value)},
                text(unicode:characters_to_list(maps:get(<<"description">>, Value)))};
        _ when T =:= <<"Nullable">>; T =:= <<"Optional">> ->
            {ls_presence, T,
                case maps:get(<<"value">>, Value) of
                    null -> none;
                    Present -> {some, literal(Present, Context)}
                end};
        _ ->
            require(integer_type(T), {unknown_scalar, T}),
            integer_field(<<"value">>, Value)
    end.

integer_field(Key, Value) ->
    case maps:get(Key, Value) of
        N when is_integer(N) -> N;
        B when is_binary(B) -> binary_to_integer(B)
    end.

hex(B) when is_binary(B) -> binary_to_integer(B, 16).

%% @doc The public scalar wire shape is shared with the Core oracle and other
%% targets. No native external-term format crosses this boundary.
%% ref:DEC-distribution-canonical-wire
wire(Value, T) when is_binary(T) -> wire(Value, type(T));
wire({ls_presence, T, Presence}, {T, Args}) ->
    #{
        <<"type">> => T,
        <<"value">> =>
            case {Presence, Args} of
                {none, _} -> null;
                {{some, V}, [Inner]} -> wire(V, Inner);
                _ -> fail(presence_wire_requires_element_type)
            end
    };
wire(Value, {T, []}) ->
    Base = #{<<"type">> => T},
    case {T, Value} of
        {<<"Bool">>, B} when is_boolean(B) -> Base#{<<"value">> => B};
        {<<"Decimal">>, {ls_decimal, C, E}} ->
            Base#{
                <<"coefficient">> => integer_to_binary(C), <<"exponent">> => integer_to_binary(E)
            };
        {<<"Rational">>, {ls_ratio, N, D}} ->
            Base#{
                <<"numerator">> => integer_to_binary(N), <<"denominator">> => integer_to_binary(D)
            };
        {_, {ls_float, W, Bits}} ->
            Digits = integer_to_binary(Bits, 16),
            Hex = string:lowercase(<<
                (binary:copy(<<"0">>, W div 4 - byte_size(Digits)))/binary, Digits/binary
            >>),
            Base#{<<"bits">> => Hex};
        {_, {ls_complex, W, R, I}} ->
            FT = float_type(W),
            Base#{<<"real">> => wire(R, FT), <<"imaginary">> => wire(I, FT)};
        {<<"Text">>, B} ->
            Base#{<<"units">> => unicode:characters_to_list(B)};
        {<<"Bytes">>, B} ->
            Base#{<<"units">> => binary_to_list(B)};
        {_, {ls_raw, _, Units}} ->
            Base#{<<"units">> => Units};
        {_, {ls_symbol, {_, Id}, Desc}} ->
            Base#{<<"id">> => Id, <<"description">> => Desc};
        {_, N} when is_integer(N) ->
            Base#{
                <<"value">> =>
                    case integer_type(T) of
                        true -> integer_to_binary(N);
                        false -> N
                    end
            };
        {_, A} when A =:= ls_unit; A =:= ls_null; A =:= ls_undefined -> Base;
        _ ->
            fail({invalid_scalar_wire, T})
    end.

%% @doc A bridge checks the specification's width and domain, irrespective of
%% the BEAM word size. Containers keep their presence and constructor tags.
%% ref:DEC-explicit-machine-profile ref:DEC-portable-exact-arithmetic
validate(Value, Name, Bits) when is_binary(Name) ->
    validate(Value, type(Name), Bits);
validate(Value, {Name, []}, Bits) ->
    case {Name, Value} of
        {<<"Bool">>, B} when is_boolean(B) -> B;
        {<<"Text">>, B} when is_binary(B) ->
            require(is_list(unicode:characters_to_list(B)), invalid_unicode),
            B;
        {<<"Bytes">>, B} when is_binary(B) -> B;
        {<<"Char">>, N} ->
            unit(Name, N);
        {<<"CodePoint">>, N} ->
            unit(Name, N);
        {<<"CodeUnit16">>, N} ->
            unit(Name, N);
        {<<"CodePointText">>, {ls_raw, Name, Units}} ->
            {ls_raw, Name, checked_units(Name, Units)};
        {<<"Utf16Text">>, {ls_raw, Name, Units}} ->
            {ls_raw, Name, checked_units(Name, Units)};
        {<<"Decimal">>, {ls_decimal, C, E}} when is_integer(C), is_integer(E) -> Value;
        {<<"Rational">>, {ls_ratio, N, D}} ->
            ratio(N, D);
        {<<"Float32">>, {ls_float, 32, B}} ->
            float_bits(32, B);
        {<<"Float64">>, {ls_float, 64, B}} ->
            float_bits(64, B);
        {<<"Complex64">>, {ls_complex, 32, R, I}} ->
            {ls_complex, 32, validate(R, <<"Float32">>, Bits), validate(I, <<"Float32">>, Bits)};
        {<<"Complex128">>, {ls_complex, 64, R, I}} ->
            {ls_complex, 64, validate(R, <<"Float64">>, Bits), validate(I, <<"Float64">>, Bits)};
        {<<"Symbol">>, {ls_symbol, _, D}} when is_binary(D) -> Value;
        {<<"Unit">>, ls_unit} ->
            Value;
        {<<"Null">>, ls_null} ->
            Value;
        {<<"Undefined">>, ls_undefined} ->
            Value;
        _ ->
            require(integer_type(Name) andalso is_integer(Value), {invalid_value, Name}),
            check_bounds(Value, Name, Bits)
    end;
validate(Value, {<<"List">>, [Element]}, Bits) when is_list(Value) ->
    [validate(V, Element, Bits) || V <- Value];
validate({ls_data, <<"Maybe::Absent">>, []} = V, {<<"Maybe">>, [_]}, _) ->
    V;
validate({ls_data, <<"Maybe::Present">>, [V]}, {<<"Maybe">>, [T]}, Bits) ->
    {ls_data, <<"Maybe::Present">>, [validate(V, T, Bits)]};
validate({ls_data, <<"Either::Left">>, [V]}, {<<"Either">>, [T, _]}, Bits) ->
    {ls_data, <<"Either::Left">>, [validate(V, T, Bits)]};
validate({ls_data, <<"Either::Right">>, [V]}, {<<"Either">>, [_, T]}, Bits) ->
    {ls_data, <<"Either::Right">>, [validate(V, T, Bits)]};
validate({ls_presence, Kind, Presence}, {Kind, [T]}, Bits) when
    Kind =:= <<"Nullable">>; Kind =:= <<"Optional">>
->
    {ls_presence, Kind,
        case Presence of
            none -> none;
            {some, V} -> {some, validate(V, T, Bits)}
        end};
validate(_, T, _) ->
    fail({invalid_value, T}).

convert(V, T, Bits) when is_binary(T) -> convert(V, type(T), Bits);
convert(V, {T, []}, Bits) ->
    case T of
        <<"Rational">> ->
            {N, D} = exact(V),
            ratio(N, D);
        <<"Decimal">> ->
            {N, D} = exact(V),
            finite_decimal(N, D);
        <<"Float32">> ->
            to_float(V, 32);
        <<"Float64">> ->
            to_float(V, 64);
        <<"Complex64">> ->
            to_complex(V, 32);
        <<"Complex128">> ->
            to_complex(V, 64);
        _ ->
            case integer_type(T) of
                true ->
                    {N, D} = exact(V),
                    require(N rem D =:= 0, {fractional_conversion, T}),
                    check_bounds(N div D, T, Bits);
                false ->
                    validate(V, {T, []}, Bits)
            end
    end;
convert(ls_null, {<<"Nullable">>, [_]}, _) ->
    {ls_presence, <<"Nullable">>, none};
convert(ls_undefined, {<<"Optional">>, [_]}, _) ->
    {ls_presence, <<"Optional">>, none};
convert({ls_presence, Kind, P}, {Kind, [T]}, Bits) when
    Kind =:= <<"Nullable">>; Kind =:= <<"Optional">>
->
    {ls_presence, Kind,
        case P of
            none -> none;
            {some, V} -> {some, convert(V, T, Bits)}
        end};
convert(V, T, Bits) ->
    validate(V, T, Bits).

integer_type(T) ->
    lists:member(T, [
        <<"Int8">>,
        <<"Int16">>,
        <<"Int32">>,
        <<"Int64">>,
        <<"UInt8">>,
        <<"UInt16">>,
        <<"UInt32">>,
        <<"UInt64">>,
        <<"IntSize">>,
        <<"UIntSize">>,
        <<"UIntPtr">>,
        <<"Integer">>,
        <<"BigInt">>,
        <<"BigUInt">>
    ]).

bounds(T, Bits) ->
    require(Bits =:= 32 orelse Bits =:= 64, invalid_machine_bits),
    case T of
        <<"Integer">> -> {none, none};
        <<"BigInt">> -> {none, none};
        <<"BigUInt">> -> {0, none};
        <<"IntSize">> -> signed_bounds(Bits);
        <<"UIntSize">> -> {0, (1 bsl Bits) - 1};
        <<"UIntPtr">> -> {0, (1 bsl Bits) - 1};
        <<"Int", W/binary>> -> signed_bounds(binary_to_integer(W));
        <<"UInt", W/binary>> -> {0, (1 bsl binary_to_integer(W)) - 1};
        _ -> fail({unknown_integer, T})
    end.

signed_bounds(W) -> {-(1 bsl (W - 1)), (1 bsl (W - 1)) - 1}.
check_bounds(V, T, Bits) ->
    {Lo, Hi} = bounds(T, Bits),
    require(
        (Lo =:= none orelse V >= Lo) andalso (Hi =:= none orelse V =< Hi),
        {integer_out_of_range, T}
    ),
    V.

%% @doc Type keys are parsed without creating atoms from input. Parentheses
%% preserve the boundaries of nested Either and presence arguments.
%% ref:DEC-portable-exact-arithmetic
type(T) when is_tuple(T) -> T;
type(T) when is_binary(T) ->
    {Parts, Rest} = type_parts(type_tokens(binary_to_list(T), [], []), []),
    require(Rest =:= [], invalid_type_key),
    type_application(Parts).

type_tokens([], Word, Acc) ->
    lists:reverse(flush_word(Word, Acc));
type_tokens([C | Cs], Word, Acc) when C =:= $(; C =:= $) ->
    type_tokens(Cs, [], [C | flush_word(Word, Acc)]);
type_tokens([C | Cs], Word, Acc) when C =:= $\s; C =:= $\t ->
    type_tokens(Cs, [], flush_word(Word, Acc));
type_tokens([C | Cs], Word, Acc) ->
    type_tokens(Cs, [C | Word], Acc).
flush_word([], Acc) -> Acc;
flush_word(Word, Acc) -> [list_to_binary(lists:reverse(Word)) | Acc].
type_parts([], Acc) ->
    {lists:reverse(Acc), []};
type_parts([$) | Rest], Acc) ->
    {lists:reverse(Acc), [$) | Rest]};
type_parts([$( | Rest], Acc) ->
    {Inner, After} = type_parts(Rest, []),
    case After of
        [$) | Next] -> type_parts(Next, [type_application(Inner) | Acc]);
        _ -> fail(invalid_type_key)
    end;
type_parts([Word | Rest], Acc) ->
    type_parts(Rest, [{Word, []} | Acc]).
type_application([{Name, []}]) ->
    {Name, []};
type_application([{Name, []} | Args]) when
    Name =:= <<"List">>;
    Name =:= <<"Maybe">>;
    Name =:= <<"Optional">>;
    Name =:= <<"Nullable">>
->
    {Name, [type_application(Args)]};
type_application([{Name, []} | Args]) ->
    {Name, Args};
type_application([T]) ->
    T;
type_application(_) ->
    fail(invalid_type_key).

%% @doc Fractions are normalized with a positive denominator; decimal
%% conversion succeeds only when its expansion terminates in base ten.
%% ref:decimal-arithmetic
ratio(N, D) when is_integer(N), is_integer(D), D =/= 0 ->
    G = gcd(abs(N), abs(D)),
    S =
        case D < 0 of
            true -> -1;
            false -> 1
        end,
    {ls_ratio, S * N div G, abs(D) div G};
ratio(_, _) ->
    fail(invalid_rational).
decimal(C, E) when is_integer(C), is_integer(E) -> {ls_decimal, C, E}.
gcd(A, 0) -> A;
gcd(A, B) -> gcd(B, A rem B).
pow(_, 0) ->
    1;
pow(A, N) when N > 0 ->
    H = pow(A, N div 2),
    case N rem 2 of
        0 -> H * H;
        1 -> H * H * A
    end.
exact(N) when is_integer(N) -> {N, 1};
exact({ls_ratio, N, D}) ->
    {N, D};
exact({ls_decimal, 0, E}) when is_integer(E) -> {0, 1};
exact({ls_decimal, C, E}) when E >= 0 -> {C * pow(10, E), 1};
exact({ls_decimal, C, E}) ->
    normalized(C, pow(10, -E));
exact({ls_float, _, _} = F) ->
    case decode_float(F) of
        {finite, Sign, Mantissa, Exponent} ->
            Signed =
                case Sign of
                    0 -> Mantissa;
                    1 -> -Mantissa
                end,
            case Exponent >= 0 of
                true -> {Signed bsl Exponent, 1};
                false -> normalized(Signed, 1 bsl (-Exponent))
            end;
        _ ->
            fail(non_finite_exact_conversion)
    end;
exact(_) ->
    fail(exact_number_required).
normalized(N, D) ->
    {ls_ratio, RN, RD} = ratio(N, D),
    {RN, RD}.
finite_decimal(N, D) ->
    {RN, RD} = normalized(N, D),
    {D2, Twos} = factors(RD, 2, 0),
    {D5, Fives} = factors(D2, 5, 0),
    require(D5 =:= 1, non_terminating_decimal),
    Scale = max(Twos, Fives),
    decimal(RN * pow(2, Scale - Twos) * pow(5, Scale - Fives), -Scale).
factors(N, Factor, Count) ->
    case N rem Factor of
        0 -> factors(N div Factor, Factor, Count + 1);
        _ -> {N, Count}
    end.

%% @doc IEEE encoding rounds an exact ratio once, to nearest with ties to
%% even, including the subnormal/normal and finite/infinity boundaries.
%% ref:ieee-754
float_bits(W, Bits) when
    (W =:= 32 orelse W =:= 64),
    is_integer(Bits),
    Bits >= 0,
    Bits < (1 bsl W)
->
    {ls_float, W, Bits};
float_bits(_, _) ->
    fail(invalid_ieee_bits).
format(32) -> {23, 8, 127};
format(64) -> {52, 11, 1023}.
float_type(32) -> <<"Float32">>;
float_type(64) -> <<"Float64">>.
decode_float({ls_float, W, Bits}) ->
    {P, E, Bias} = format(W),
    Sign = Bits bsr (W - 1),
    Exp = (Bits bsr P) band ((1 bsl E) - 1),
    Fraction = Bits band ((1 bsl P) - 1),
    case {Exp, Fraction} of
        {Top, 0} when Top =:= (1 bsl E) - 1 -> {infinity, Sign};
        {Top, _} when Top =:= (1 bsl E) - 1 -> nan;
        {0, F} -> {finite, Sign, F, 1 - Bias - P};
        {X, F} -> {finite, Sign, (1 bsl P) + F, X - Bias - P}
    end.
float_class(F) ->
    case decode_float(F) of
        nan -> nan;
        {infinity, _} -> infinity;
        {finite, _, 0, _} -> zero;
        _ -> finite
    end.
float_sign({ls_float, W, B}) -> B bsr (W - 1).
float_zero(W, S) -> float_bits(W, S bsl (W - 1)).
float_infinity(W, S) ->
    {P, E, _} = format(W),
    float_bits(W, (S bsl (W - 1)) bor (((1 bsl E) - 1) bsl P)).
float_nan(W) ->
    {P, _, _} = format(W),
    {ls_float, W, Inf} = float_infinity(W, 0),
    float_bits(W, Inf bor (1 bsl (P - 1))).
float_from_ratio(W, 0, D, ZeroSign) when D =/= 0 -> float_zero(W, ZeroSign);
float_from_ratio(W, N, D, _) when D =/= 0 ->
    {P, _, Bias} = format(W),
    S =
        case (N < 0) =/= (D < 0) of
            true -> 1;
            false -> 0
        end,
    AN = abs(N),
    AD = abs(D),
    Exp = max(1 - Bias, floor_log2(AN, AD)),
    Shift = P - Exp,
    Mantissa =
        case Shift >= 0 of
            true -> round_ratio(AN bsl Shift, AD);
            false -> round_ratio(AN, AD bsl (-Shift))
        end,
    {M, E} =
        case Mantissa >= (1 bsl (P + 1)) of
            true -> {Mantissa bsr 1, Exp + 1};
            false -> {Mantissa, Exp}
        end,
    case E > Bias of
        true ->
            float_infinity(W, S);
        false ->
            EncodedExp =
                case M < (1 bsl P) of
                    true -> 0;
                    false -> E + Bias
                end,
            float_bits(W, (S bsl (W - 1)) bor (EncodedExp bsl P) bor (M band ((1 bsl P) - 1)))
    end;
float_from_ratio(_, _, _, _) ->
    fail(zero_denominator).
floor_log2(N, D) ->
    Guess = bit_length(N) - bit_length(D),
    Below =
        case Guess >= 0 of
            true -> N < (D bsl Guess);
            false -> (N bsl (-Guess)) < D
        end,
    case Below of
        true -> Guess - 1;
        false -> Guess
    end.
bit_length(0) ->
    0;
bit_length(N) ->
    B = binary:encode_unsigned(N),
    <<Head, _/binary>> = B,
    8 * (byte_size(B) - 1) + byte_bits(Head).
byte_bits(0) -> 0;
byte_bits(N) -> 1 + byte_bits(N bsr 1).
round_ratio(N, D) ->
    Q = N div D,
    R = N rem D,
    case 2 * R > D orelse (2 * R =:= D andalso Q rem 2 =:= 1) of
        true -> Q + 1;
        false -> Q
    end.
float_from_native(W, F) when is_float(F) ->
    <<B:64/unsigned>> = <<F:64/float>>,
    to_float(float_bits(64, B), W).
float_to_native({ls_float, W, B} = F) ->
    require(
        float_class(F) =/= nan andalso float_class(F) =/= infinity,
        non_finite_native_float
    ),
    <<Native:W/float>> = <<B:W/unsigned>>,
    Native.
to_float({ls_float, W, _} = F, W) ->
    F;
to_float({ls_float, _, _} = F, W) ->
    case decode_float(F) of
        nan ->
            float_nan(W);
        {infinity, Sign} ->
            float_infinity(W, Sign);
        _ ->
            {N, D} = exact(F),
            float_from_ratio(W, N, D, float_sign(F))
    end;
to_float(V, W) ->
    {N, D} = exact(V),
    float_from_ratio(W, N, D, 0).
same_ratio({A, B}, {C, D}) -> A * D =:= C * B.
to_complex({ls_complex, _, R, I}, W) ->
    {ls_complex, W, to_float(R, W), to_float(I, W)};
to_complex(V, W) ->
    {ls_complex, W, to_float(V, W), float_zero(W, 0)}.

%% @doc Arithmetic handles IEEE exceptional values before exact finite
%% computation; it never relies on badarith to guess an infinity's sign.
%% ref:ieee-754
float_binary(Op, {ls_float, WA, _} = A, {ls_float, WB, _} = B) ->
    W = max(WA, WB),
    AF = to_float(A, W),
    BF = to_float(B, W),
    float_op(Op, W, AF, BF, float_class(AF), float_class(BF)).
float_op(_, W, _, _, nan, _) ->
    float_nan(W);
float_op(_, W, _, _, _, nan) ->
    float_nan(W);
float_op(<<"-">>, W, A, B, CA, CB) ->
    float_op(<<"+">>, W, A, negate(B), CA, CB);
float_op(<<"+">>, W, A, B, infinity, infinity) ->
    case float_sign(A) =:= float_sign(B) of
        true -> A;
        false -> float_nan(W)
    end;
float_op(<<"+">>, _, A, _, infinity, _) ->
    A;
float_op(<<"+">>, _, _, B, _, infinity) ->
    B;
float_op(<<"*">>, W, _, _, infinity, zero) ->
    float_nan(W);
float_op(<<"*">>, W, _, _, zero, infinity) ->
    float_nan(W);
float_op(<<"*">>, W, A, B, CA, CB) when CA =:= infinity; CB =:= infinity ->
    float_infinity(W, float_sign(A) bxor float_sign(B));
float_op(<<"/">>, W, _, _, infinity, infinity) ->
    float_nan(W);
float_op(<<"/">>, W, _, _, zero, zero) ->
    float_nan(W);
float_op(<<"/">>, W, A, B, infinity, _) ->
    float_infinity(W, float_sign(A) bxor float_sign(B));
float_op(<<"/">>, W, A, B, _, zero) ->
    float_infinity(W, float_sign(A) bxor float_sign(B));
float_op(<<"/">>, W, A, B, _, infinity) ->
    float_zero(W, float_sign(A) bxor float_sign(B));
float_op(Op, W, A, B, _, _) ->
    {AN, AD} = exact(A),
    {BN, BD} = exact(B),
    {N, D, ZeroSign} =
        case Op of
            <<"+">> -> {AN * BD + BN * AD, AD * BD, float_sign(A) band float_sign(B)};
            <<"*">> -> {AN * BN, AD * BD, float_sign(A) bxor float_sign(B)};
            <<"/">> -> {AN * BD, AD * BN, float_sign(A) bxor float_sign(B)};
            _ -> fail({unknown_float_operation, Op})
        end,
    float_from_ratio(W, N, D, ZeroSign).

float_compare(A, B) ->
    case {decode_float(A), decode_float(B)} of
        {nan, _} -> unordered;
        {_, nan} -> unordered;
        {{infinity, S}, {infinity, S}} -> 0;
        {{infinity, 1}, _} -> -1;
        {_, {infinity, 1}} -> 1;
        {{infinity, 0}, _} -> 1;
        {_, {infinity, 0}} -> -1;
        _ -> compare_ratios(exact(A), exact(B))
    end.
compare_ratios({A, B}, {C, D}) -> order(A * D, C * B).
order(A, B) when A < B -> -1;
order(A, B) when A > B -> 1;
order(_, _) -> 0.

negate(N) when is_integer(N) -> -N;
negate({ls_ratio, N, D}) -> ratio(-N, D);
negate({ls_decimal, C, E}) -> decimal(-C, E);
negate({ls_float, W, B}) -> float_bits(W, B bxor (1 bsl (W - 1)));
negate({ls_complex, W, R, I}) -> {ls_complex, W, negate(R), negate(I)}.

%% Generated code names each operation; TA and TB are the operands' types.
add(A, B, TA, TB) -> binary(<<"+">>, A, B, TA, TB).
subtract(A, B, TA, TB) -> binary(<<"-">>, A, B, TA, TB).
multiply(A, B, TA, TB) -> binary(<<"*">>, A, B, TA, TB).
divide(A, B, TA, TB) -> binary(<<"/">>, A, B, TA, TB).
quotient(A, B, TA, TB) -> binary(<<"quot">>, A, B, TA, TB).
remainder(A, B, TA, TB) -> binary(<<"rem">>, A, B, TA, TB).
power(A, B, TA, TB) -> binary(<<"pow">>, A, B, TA, TB).
less(A, B, TA, TB) -> binary(<<"<">>, A, B, TA, TB).
less_or_equal(A, B, TA, TB) -> binary(<<"<=">>, A, B, TA, TB).
greater(A, B, TA, TB) -> binary(<<">">>, A, B, TA, TB).
greater_or_equal(A, B, TA, TB) -> binary(<<">=">>, A, B, TA, TB).
not_equal(A, B) -> not equal(A, B).

binary(<<"==">>, A, B, _, _) ->
    equal(A, B);
binary(<<"!=">>, A, B, _, _) ->
    not equal(A, B);
binary(Op, A, B, TA, TB) when
    Op =:= <<"<">>;
    Op =:= <<"<=">>;
    Op =:= <<">">>;
    Op =:= <<">=">>
->
    Order =
        case inexact_width(TA) > 0 orelse inexact_width(TB) > 0 of
            true -> float_compare(A, B);
            false -> compare(A, B)
        end,
    relation(Op, Order);
binary(Op, A, B, TA, TB) ->
    require(
        (inexact_width(TA) > 0) =:= (inexact_width(TB) > 0),
        exact_inexact_mixing
    ),
    case max(inexact_width(TA), inexact_width(TB)) of
        0 ->
            exact_binary(Op, A, B, TA, TB);
        Width ->
            case is_complex_type(TA) orelse is_complex_type(TB) of
                true -> complex_binary(Op, to_complex(A, Width), to_complex(B, Width));
                false -> float_binary(Op, A, B)
            end
    end.
inexact_width(<<"Float32">>) -> 32;
inexact_width(<<"Float64">>) -> 64;
inexact_width(<<"Complex64">>) -> 32;
inexact_width(<<"Complex128">>) -> 64;
inexact_width(_) -> 0.
is_complex_type(<<"Complex64">>) -> true;
is_complex_type(<<"Complex128">>) -> true;
is_complex_type(_) -> false.
relation(_, unordered) -> false;
relation(<<"<">>, N) -> N < 0;
relation(<<"<=">>, N) -> N =< 0;
relation(<<">">>, N) -> N > 0;
relation(<<">=">>, N) -> N >= 0.
exact_binary(<<"pow">>, A, B, _, _) when is_integer(A), is_integer(B), B >= 0 -> pow(A, B);
exact_binary(<<"quot">>, A, B, _, _) when is_integer(A), is_integer(B), B =/= 0 -> A div B;
exact_binary(<<"rem">>, A, B, _, _) when is_integer(A), is_integer(B), B =/= 0 -> A rem B;
exact_binary(Op, A, B, TA, TB) ->
    {AN, AD} = exact(A),
    {BN, BD} = exact(B),
    {N, D} =
        case Op of
            <<"+">> -> {AN * BD + BN * AD, AD * BD};
            <<"-">> -> {AN * BD - BN * AD, AD * BD};
            <<"*">> -> {AN * BN, AD * BD};
            <<"/">> -> {AN * BD, AD * BN};
            _ -> fail({invalid_exact_operation, Op})
        end,
    R = ratio(N, D),
    case Op =:= <<"/">> orelse TA =:= <<"Rational">> orelse TB =:= <<"Rational">> of
        true ->
            R;
        false ->
            case TA =:= <<"Decimal">> orelse TB =:= <<"Decimal">> of
                true ->
                    finite_decimal(N, D);
                false ->
                    {ls_ratio, I, 1} = R,
                    I
            end
    end.
complex_binary(Op, {ls_complex, W, A, B}, {ls_complex, W, C, D}) ->
    F = fun float_binary/3,
    {R, I} =
        case Op of
            <<"+">> ->
                {F(Op, A, C), F(Op, B, D)};
            <<"-">> ->
                {F(Op, A, C), F(Op, B, D)};
            <<"*">> ->
                {F(<<"-">>, F(Op, A, C), F(Op, B, D)), F(<<"+">>, F(Op, A, D), F(Op, B, C))};
            <<"/">> ->
                Den = F(<<"+">>, F(<<"*">>, C, C), F(<<"*">>, D, D)),
                {
                    F(Op, F(<<"+">>, F(<<"*">>, A, C), F(<<"*">>, B, D)), Den),
                    F(Op, F(<<"-">>, F(<<"*">>, B, C), F(<<"*">>, A, D)), Den)
                }
        end,
    {ls_complex, W, R, I}.

%% @doc Structural equality recurses through values; native tuple equality
%% would incorrectly make a NaN equal to itself, even inside a container.
%% ref:DEC-portable-exact-arithmetic
equal({ls_float, _, _} = A, {ls_float, _, _} = B) ->
    float_compare(A, B) =:= 0;
equal({ls_complex, _, A, B}, {ls_complex, _, C, D}) ->
    equal(A, C) andalso equal(B, D);
equal({ls_complex, W, R, I}, {ls_float, _, _} = B) ->
    equal(R, B) andalso equal(I, float_zero(W, 0));
equal({ls_float, _, _} = A, {ls_complex, _, _, _} = B) ->
    equal(B, A);
equal({ls_symbol, A, _}, {ls_symbol, B, _}) ->
    A =:= B;
equal({ls_presence, T, {some, A}}, {ls_presence, T, {some, B}}) ->
    equal(A, B);
equal(
    {ls_data, <<"lawspec.collections::type::EqSet::EqSetItems">>, [A]},
    {ls_data, <<"lawspec.collections::type::EqSet::EqSetItems">>, [B]}
) ->
    same_members(A, B);
equal({ls_data, T, A}, {ls_data, T, B}) ->
    equal(A, B);
equal(A, B) when is_list(A), is_list(B) -> equal_lists(A, B);
equal(A, B) when is_tuple(A), is_tuple(B) ->
    case is_exact(A) andalso is_exact(B) of
        true -> same_ratio(exact(A), exact(B));
        false -> equal_lists(tuple_to_list(A), tuple_to_list(B))
    end;
equal(A, B) ->
    case is_exact(A) andalso is_exact(B) of
        true -> same_ratio(exact(A), exact(B));
        false -> A =:= B
    end.
same_members(Left, Right) ->
    lists:all(fun(V) -> lists:any(fun(C) -> equal(V, C) end, Right) end, Left) andalso
        lists:all(fun(V) -> lists:any(fun(C) -> equal(V, C) end, Left) end, Right).
distinct_members(Items) -> distinct_members(Items, []).
distinct_members([], _) ->
    true;
distinct_members([V | Rest], Previous) ->
    not lists:any(fun(C) -> equal(V, C) end, Previous) andalso
        distinct_members(Rest, [V | Previous]).
equal_lists([], []) -> true;
equal_lists([A | As], [B | Bs]) -> equal(A, B) andalso equal_lists(As, Bs);
equal_lists(_, _) -> false.
is_exact(N) when is_integer(N) -> true;
is_exact({ls_ratio, _, _}) -> true;
is_exact({ls_decimal, _, _}) -> true;
is_exact(_) -> false.

%% @doc Collection keys use LawSpec's order, which differs from Erlang's
%% term order. Floating values, symbols and distinct handles are not keys.
%% ref:DEC-portable-exact-arithmetic
compare(false, false) ->
    0;
compare(true, true) ->
    0;
compare(false, true) ->
    -1;
compare(true, false) ->
    1;
compare(A, B) when is_binary(A), is_binary(B) -> order(A, B);
compare({ls_raw, T, A}, {ls_raw, T, B}) ->
    compare_lists(A, B);
compare({ls_presence, T, none}, {ls_presence, T, none}) ->
    0;
compare({ls_presence, T, none}, {ls_presence, T, {some, _}}) ->
    -1;
compare({ls_presence, T, {some, _}}, {ls_presence, T, none}) ->
    1;
compare({ls_presence, T, {some, A}}, {ls_presence, T, {some, B}}) ->
    compare(A, B);
compare({ls_data, <<"Maybe::Absent">>, []}, {ls_data, <<"Maybe::Present">>, _}) ->
    -1;
compare({ls_data, <<"Maybe::Present">>, _}, {ls_data, <<"Maybe::Absent">>, []}) ->
    1;
compare({ls_data, T, A}, {ls_data, T, B}) ->
    compare_lists(A, B);
compare({ls_data, TA, _}, {ls_data, TB, _}) ->
    order(TA, TB);
compare(A, B) when is_list(A), is_list(B) -> compare_lists(A, B);
compare({ls_handle, _, _} = H, H) ->
    0;
compare(A, A) when A =:= ls_unit; A =:= ls_null; A =:= ls_undefined -> 0;
compare(A, B) ->
    require(is_exact(A) andalso is_exact(B), no_portable_order),
    compare_ratios(exact(A), exact(B)).
compare_lists([], []) ->
    0;
compare_lists([], _) ->
    -1;
compare_lists(_, []) ->
    1;
compare_lists([A | As], [B | Bs]) ->
    case compare(A, B) of
        0 -> compare_lists(As, Bs);
        Result -> Result
    end.

helper(<<"isNaN">>, [F], _, _) ->
    float_class(F) =:= nan;
helper(<<"isInfinite">>, [F], _, _) ->
    float_class(F) =:= infinity;
helper(<<"isFinite">>, [F], _, _) ->
    C = float_class(F),
    C =:= finite orelse C =:= zero;
helper(<<"isNegativeZero">>, [F], _, _) ->
    float_class(F) =:= zero andalso float_sign(F) =:= 1;
helper(<<"length">>, [V], _, _) when is_list(V) -> length(V);
helper(<<"length">>, [V], [<<"Bytes">>], _) ->
    byte_size(V);
helper(<<"length">>, [V], [<<"Text">>], _) ->
    length(unicode:characters_to_list(V));
helper(<<"length">>, [{ls_raw, _, V}], _, _) ->
    length(V);
helper(<<"real">>, [{ls_complex, _, R, _}], _, _) ->
    R;
helper(<<"imag">>, [{ls_complex, _, _, I}], _, _) ->
    I;
helper(<<"imaginary">>, [{ls_complex, _, _, I}], _, _) ->
    I;
helper(<<"conjugate">>, [{ls_complex, W, R, I}], _, _) ->
    {ls_complex, W, R, negate(I)};
helper(<<"abs">>, [V], _, _) ->
    case is_exact(V) of
        true ->
            {N, _} = exact(V),
            case N < 0 of
                true -> negate(V);
                false -> V
            end;
        false ->
            {ls_float, W, B} = V,
            float_bits(W, B band ((1 bsl (W - 1)) - 1))
    end;
helper(<<"round">>, [V, Places], _, _) when is_integer(Places) ->
    {N, D} = exact(V),
    {SN, SD} =
        case Places >= 0 of
            true -> {N * pow(10, Places), D};
            false -> {N, D * pow(10, -Places)}
        end,
    Q = round_ratio(abs(SN), SD),
    decimal(
        case SN < 0 of
            true -> -Q;
            false -> Q
        end,
        -Places
    );
helper(<<"startsWith">>, [Text, Prefix], _, _) ->
    byte_size(Text) >= byte_size(Prefix) andalso
        binary:part(Text, 0, byte_size(Prefix)) =:= Prefix;
helper(<<"endsWith">>, [Text, Suffix], _, _) ->
    byte_size(Text) >= byte_size(Suffix) andalso
        binary:part(Text, byte_size(Text) - byte_size(Suffix), byte_size(Suffix)) =:= Suffix;
helper(<<"textContains">>, [Text, Part], _, _) ->
    Part =:= <<>> orelse binary:match(Text, Part) =/= nomatch;
helper(<<"regexMatches">>, [Pattern, Text], _, _) ->
    lawspec_beam_regex:matches(Pattern, Text);
helper(<<"checked">>, [_], _, _) ->
    true;
helper(<<"select">>, [true, A, _], _, _) ->
    A;
helper(<<"select">>, [false, _, B], _, _) ->
    B;
helper(<<"compare">>, [A, B], _, _) ->
    Tag =
        case compare(A, B) of
            -1 -> <<"Less">>;
            0 -> <<"Equal">>;
            1 -> <<"Greater">>
        end,
    {ls_data, <<"lawspec.collections::type::Ordering::", Tag/binary>>, []};
helper(<<"isPresent">>, [{ls_presence, _, P}], _, _) ->
    P =/= none;
helper(<<"presentValue">>, [{ls_presence, _, {some, V}}], _, _) ->
    V;
helper(<<"presentValue">>, [{ls_presence, _, none}], _, _) ->
    fail(absent_presence_value);
helper(<<"negate">>, [V], _, _) ->
    negate(V);
%% Sequences: Text (UTF-8, indexed by code point), Bytes (indexed by octet)
%% and List. A slice is clamped to the sequence; at is a Maybe.
helper(<<"append">>, [A, B], _, _) when is_list(A), is_list(B) -> A ++ B;
helper(<<"append">>, [A, B], _, _) when is_binary(A), is_binary(B) -> <<A/binary, B/binary>>;
helper(<<"slice">>, [X, From, To], [Kind | _], _) when is_integer(From), is_integer(To) ->
    Items = sequence_items(X, Kind),
    Count = length(Items),
    I = clamp(From, 0, Count),
    J = clamp(To, I, Count),
    sequence_like(X, Kind, lists:sublist(Items, I + 1, J - I));
helper(<<"at">>, [X, I], [Kind | _], _) when is_integer(I) ->
    Items = sequence_items(X, Kind),
    case I >= 0 andalso I < length(Items) of
        true -> {ls_data, <<"Maybe::Present">>, [lists:nth(I + 1, Items)]};
        false -> {ls_data, <<"Maybe::Absent">>, []}
    end;
helper(<<"range">>, [Lo, Hi], _, _) when is_integer(Lo), is_integer(Hi) ->
    lists:seq(Lo, Hi - 1);
helper(<<"octets">>, [B], _, _) when is_binary(B) -> binary_to_list(B);
helper(<<"bytesOf">>, [Xs], _, _) when is_list(Xs) -> list_to_binary(Xs);
helper(<<"utf8">>, [T], _, _) when is_binary(T) -> T;
helper(<<"utf16">>, [T], _, _) when is_binary(T) ->
    Units = unicode:characters_to_binary(T, utf8, {utf16, big}),
    {ls_raw, <<"Utf16Text">>, [U || <<U:16>> <= Units]};
helper(<<"textOf">>, [N], _, _) when is_integer(N) -> integer_to_binary(N);
helper(<<"join">>, [Separator, Parts], _, _) when is_binary(Separator), is_list(Parts) ->
    iolist_to_binary(lists:join(Separator, Parts));
helper(<<"split">>, [Separator, Text], _, _) when is_binary(Separator), is_binary(Text) ->
    text_split(Separator, Text);
helper(<<"trim">>, [Text], _, _) when is_binary(Text) -> text_trim(Text);
helper(<<"isUnicodeWhitespace">>, [Text], _, _) when is_binary(Text) ->
    text_is_unicode_whitespace(Text);
helper(<<"trimAsciiControl">>, [Text], _, _) when is_binary(Text) ->
    text_trim_ascii_control(Text);
helper(<<"caseFold">>, [Text], _, _) when is_binary(Text) ->
    text_case_fold(Text);
helper(<<"blake3">>, [Data], _, _) when is_binary(Data) -> blake3(Data);
helper(<<"blake3Keyed">>, [Key, Data], _, _) when is_binary(Key), is_binary(Data) ->
    blake3_keyed(Key, Data);
helper(<<"blake3DeriveKey">>, [Context, Data], _, _) when is_binary(Context), is_binary(Data) ->
    blake3_derive_key(Context, Data);
helper(<<"words">>, [Text], _, _) when is_binary(Text) -> text_words(Text);
helper(<<"lines">>, [Text], _, _) when is_binary(Text) -> text_lines(Text);
helper(Op, [A, B], [TA, TB], _) when Op =:= <<"quot">>; Op =:= <<"rem">>; Op =:= <<"pow">> ->
    binary(Op, A, B, TA, TB);
helper(Name, [V], _, Bits) ->
    convert(V, Name, Bits);
helper(Name, _, _, _) ->
    fail({unknown_helper, Name}).

%% Unicode White_Space, the same set on every target.
text_white_space(C) when C >= 16#09, C =< 16#0D -> true;
text_white_space(C) when C >= 16#2000, C =< 16#200A -> true;
text_white_space(C) ->
    lists:member(C, [16#20, 16#85, 16#A0, 16#1680, 16#2028, 16#2029, 16#202F, 16#205F, 16#3000]).

%% The pieces between occurrences of a separator; an empty separator divides
%% nothing.
text_split(<<>>, Text) -> [Text];
text_split(Separator, Text) -> binary:split(Text, Separator, [global]).

text_trim(<<C/utf8, Rest/binary>> = Text) ->
    case text_white_space(C) of
        true -> text_trim(Rest);
        false -> binary:part(Text, 0, text_end(Text, 0, 0))
    end;
text_trim(<<>>) ->
    <<>>.

%% The size in bytes up to the end of the last character that is not white
%% space.
text_end(<<C/utf8, Rest/binary>>, At, End) ->
    Next = At + byte_size(<<C/utf8>>),
    case text_white_space(C) of
        true -> text_end(Rest, Next, End);
        false -> text_end(Rest, Next, Next)
    end;
text_end(<<>>, _, End) ->
    End.

%% Whether every code point is Unicode White_Space; the empty text is.
text_is_unicode_whitespace(<<C/utf8, Rest/binary>>) ->
    text_white_space(C) andalso text_is_unicode_whitespace(Rest);
text_is_unicode_whitespace(<<>>) ->
    true.

%% The text without the code points up to U+0020 at its two ends.
text_trim_ascii_control(<<C/utf8, Rest/binary>>) when C =< 16#20 ->
    text_trim_ascii_control(Rest);
text_trim_ascii_control(Text) ->
    binary:part(Text, 0, text_control_end(Text, 0, 0)).

%% The size in bytes up to the end of the last character above U+0020.
text_control_end(<<C/utf8, Rest/binary>>, At, End) ->
    Next = At + byte_size(<<C/utf8>>),
    case C =< 16#20 of
        true -> text_control_end(Rest, Next, End);
        false -> text_control_end(Rest, Next, Next)
    end;
text_control_end(<<>>, _, End) ->
    End.

%% Unicode 17.0.0 full default case folding (CaseFolding.txt, statuses C and F), the
%% mapping prelude.caseFold applies: "code:folded" pairs in hex, the folded code points
%% separated by spaces. test/RestrictionCaseFoldSpec.hs checks that every runtime's copy
%% is the pinned file's. ref:DEC-restriction-case-fold
-define(CASE_FOLD_TABLE, <<
    "41:61;42:62;43:63;44:64;45:65;46:66;47:67;48:68;49:69;4a:6a;"
    "4b:6b;4c:6c;4d:6d;4e:6e;4f:6f;50:70;51:71;52:72;53:73;54:74;"
    "55:75;56:76;57:77;58:78;59:79;5a:7a;b5:3bc;c0:e0;c1:e1;c2:e2;"
    "c3:e3;c4:e4;c5:e5;c6:e6;c7:e7;c8:e8;c9:e9;ca:ea;cb:eb;cc:ec;"
    "cd:ed;ce:ee;cf:ef;d0:f0;d1:f1;d2:f2;d3:f3;d4:f4;d5:f5;d6:f6;"
    "d8:f8;d9:f9;da:fa;db:fb;dc:fc;dd:fd;de:fe;df:73 73;100:101;"
    "102:103;104:105;106:107;108:109;10a:10b;10c:10d;10e:10f;110:111;"
    "112:113;114:115;116:117;118:119;11a:11b;11c:11d;11e:11f;120:121;"
    "122:123;124:125;126:127;128:129;12a:12b;12c:12d;12e:12f;"
    "130:69 307;132:133;134:135;136:137;139:13a;13b:13c;13d:13e;"
    "13f:140;141:142;143:144;145:146;147:148;149:2bc 6e;14a:14b;"
    "14c:14d;14e:14f;150:151;152:153;154:155;156:157;158:159;15a:15b;"
    "15c:15d;15e:15f;160:161;162:163;164:165;166:167;168:169;16a:16b;"
    "16c:16d;16e:16f;170:171;172:173;174:175;176:177;178:ff;179:17a;"
    "17b:17c;17d:17e;17f:73;181:253;182:183;184:185;186:254;187:188;"
    "189:256;18a:257;18b:18c;18e:1dd;18f:259;190:25b;191:192;193:260;"
    "194:263;196:269;197:268;198:199;19c:26f;19d:272;19f:275;1a0:1a1;"
    "1a2:1a3;1a4:1a5;1a6:280;1a7:1a8;1a9:283;1ac:1ad;1ae:288;1af:1b0;"
    "1b1:28a;1b2:28b;1b3:1b4;1b5:1b6;1b7:292;1b8:1b9;1bc:1bd;1c4:1c6;"
    "1c5:1c6;1c7:1c9;1c8:1c9;1ca:1cc;1cb:1cc;1cd:1ce;1cf:1d0;1d1:1d2;"
    "1d3:1d4;1d5:1d6;1d7:1d8;1d9:1da;1db:1dc;1de:1df;1e0:1e1;1e2:1e3;"
    "1e4:1e5;1e6:1e7;1e8:1e9;1ea:1eb;1ec:1ed;1ee:1ef;1f0:6a 30c;"
    "1f1:1f3;1f2:1f3;1f4:1f5;1f6:195;1f7:1bf;1f8:1f9;1fa:1fb;1fc:1fd;"
    "1fe:1ff;200:201;202:203;204:205;206:207;208:209;20a:20b;20c:20d;"
    "20e:20f;210:211;212:213;214:215;216:217;218:219;21a:21b;21c:21d;"
    "21e:21f;220:19e;222:223;224:225;226:227;228:229;22a:22b;22c:22d;"
    "22e:22f;230:231;232:233;23a:2c65;23b:23c;23d:19a;23e:2c66;"
    "241:242;243:180;244:289;245:28c;246:247;248:249;24a:24b;24c:24d;"
    "24e:24f;345:3b9;370:371;372:373;376:377;37f:3f3;386:3ac;388:3ad;"
    "389:3ae;38a:3af;38c:3cc;38e:3cd;38f:3ce;390:3b9 308 301;391:3b1;"
    "392:3b2;393:3b3;394:3b4;395:3b5;396:3b6;397:3b7;398:3b8;399:3b9;"
    "39a:3ba;39b:3bb;39c:3bc;39d:3bd;39e:3be;39f:3bf;3a0:3c0;3a1:3c1;"
    "3a3:3c3;3a4:3c4;3a5:3c5;3a6:3c6;3a7:3c7;3a8:3c8;3a9:3c9;3aa:3ca;"
    "3ab:3cb;3b0:3c5 308 301;3c2:3c3;3cf:3d7;3d0:3b2;3d1:3b8;3d5:3c6;"
    "3d6:3c0;3d8:3d9;3da:3db;3dc:3dd;3de:3df;3e0:3e1;3e2:3e3;3e4:3e5;"
    "3e6:3e7;3e8:3e9;3ea:3eb;3ec:3ed;3ee:3ef;3f0:3ba;3f1:3c1;3f4:3b8;"
    "3f5:3b5;3f7:3f8;3f9:3f2;3fa:3fb;3fd:37b;3fe:37c;3ff:37d;400:450;"
    "401:451;402:452;403:453;404:454;405:455;406:456;407:457;408:458;"
    "409:459;40a:45a;40b:45b;40c:45c;40d:45d;40e:45e;40f:45f;410:430;"
    "411:431;412:432;413:433;414:434;415:435;416:436;417:437;418:438;"
    "419:439;41a:43a;41b:43b;41c:43c;41d:43d;41e:43e;41f:43f;420:440;"
    "421:441;422:442;423:443;424:444;425:445;426:446;427:447;428:448;"
    "429:449;42a:44a;42b:44b;42c:44c;42d:44d;42e:44e;42f:44f;460:461;"
    "462:463;464:465;466:467;468:469;46a:46b;46c:46d;46e:46f;470:471;"
    "472:473;474:475;476:477;478:479;47a:47b;47c:47d;47e:47f;480:481;"
    "48a:48b;48c:48d;48e:48f;490:491;492:493;494:495;496:497;498:499;"
    "49a:49b;49c:49d;49e:49f;4a0:4a1;4a2:4a3;4a4:4a5;4a6:4a7;4a8:4a9;"
    "4aa:4ab;4ac:4ad;4ae:4af;4b0:4b1;4b2:4b3;4b4:4b5;4b6:4b7;4b8:4b9;"
    "4ba:4bb;4bc:4bd;4be:4bf;4c0:4cf;4c1:4c2;4c3:4c4;4c5:4c6;4c7:4c8;"
    "4c9:4ca;4cb:4cc;4cd:4ce;4d0:4d1;4d2:4d3;4d4:4d5;4d6:4d7;4d8:4d9;"
    "4da:4db;4dc:4dd;4de:4df;4e0:4e1;4e2:4e3;4e4:4e5;4e6:4e7;4e8:4e9;"
    "4ea:4eb;4ec:4ed;4ee:4ef;4f0:4f1;4f2:4f3;4f4:4f5;4f6:4f7;4f8:4f9;"
    "4fa:4fb;4fc:4fd;4fe:4ff;500:501;502:503;504:505;506:507;508:509;"
    "50a:50b;50c:50d;50e:50f;510:511;512:513;514:515;516:517;518:519;"
    "51a:51b;51c:51d;51e:51f;520:521;522:523;524:525;526:527;528:529;"
    "52a:52b;52c:52d;52e:52f;531:561;532:562;533:563;534:564;535:565;"
    "536:566;537:567;538:568;539:569;53a:56a;53b:56b;53c:56c;53d:56d;"
    "53e:56e;53f:56f;540:570;541:571;542:572;543:573;544:574;545:575;"
    "546:576;547:577;548:578;549:579;54a:57a;54b:57b;54c:57c;54d:57d;"
    "54e:57e;54f:57f;550:580;551:581;552:582;553:583;554:584;555:585;"
    "556:586;587:565 582;10a0:2d00;10a1:2d01;10a2:2d02;10a3:2d03;"
    "10a4:2d04;10a5:2d05;10a6:2d06;10a7:2d07;10a8:2d08;10a9:2d09;"
    "10aa:2d0a;10ab:2d0b;10ac:2d0c;10ad:2d0d;10ae:2d0e;10af:2d0f;"
    "10b0:2d10;10b1:2d11;10b2:2d12;10b3:2d13;10b4:2d14;10b5:2d15;"
    "10b6:2d16;10b7:2d17;10b8:2d18;10b9:2d19;10ba:2d1a;10bb:2d1b;"
    "10bc:2d1c;10bd:2d1d;10be:2d1e;10bf:2d1f;10c0:2d20;10c1:2d21;"
    "10c2:2d22;10c3:2d23;10c4:2d24;10c5:2d25;10c7:2d27;10cd:2d2d;"
    "13f8:13f0;13f9:13f1;13fa:13f2;13fb:13f3;13fc:13f4;13fd:13f5;"
    "1c80:432;1c81:434;1c82:43e;1c83:441;1c84:442;1c85:442;1c86:44a;"
    "1c87:463;1c88:a64b;1c89:1c8a;1c90:10d0;1c91:10d1;1c92:10d2;"
    "1c93:10d3;1c94:10d4;1c95:10d5;1c96:10d6;1c97:10d7;1c98:10d8;"
    "1c99:10d9;1c9a:10da;1c9b:10db;1c9c:10dc;1c9d:10dd;1c9e:10de;"
    "1c9f:10df;1ca0:10e0;1ca1:10e1;1ca2:10e2;1ca3:10e3;1ca4:10e4;"
    "1ca5:10e5;1ca6:10e6;1ca7:10e7;1ca8:10e8;1ca9:10e9;1caa:10ea;"
    "1cab:10eb;1cac:10ec;1cad:10ed;1cae:10ee;1caf:10ef;1cb0:10f0;"
    "1cb1:10f1;1cb2:10f2;1cb3:10f3;1cb4:10f4;1cb5:10f5;1cb6:10f6;"
    "1cb7:10f7;1cb8:10f8;1cb9:10f9;1cba:10fa;1cbd:10fd;1cbe:10fe;"
    "1cbf:10ff;1e00:1e01;1e02:1e03;1e04:1e05;1e06:1e07;1e08:1e09;"
    "1e0a:1e0b;1e0c:1e0d;1e0e:1e0f;1e10:1e11;1e12:1e13;1e14:1e15;"
    "1e16:1e17;1e18:1e19;1e1a:1e1b;1e1c:1e1d;1e1e:1e1f;1e20:1e21;"
    "1e22:1e23;1e24:1e25;1e26:1e27;1e28:1e29;1e2a:1e2b;1e2c:1e2d;"
    "1e2e:1e2f;1e30:1e31;1e32:1e33;1e34:1e35;1e36:1e37;1e38:1e39;"
    "1e3a:1e3b;1e3c:1e3d;1e3e:1e3f;1e40:1e41;1e42:1e43;1e44:1e45;"
    "1e46:1e47;1e48:1e49;1e4a:1e4b;1e4c:1e4d;1e4e:1e4f;1e50:1e51;"
    "1e52:1e53;1e54:1e55;1e56:1e57;1e58:1e59;1e5a:1e5b;1e5c:1e5d;"
    "1e5e:1e5f;1e60:1e61;1e62:1e63;1e64:1e65;1e66:1e67;1e68:1e69;"
    "1e6a:1e6b;1e6c:1e6d;1e6e:1e6f;1e70:1e71;1e72:1e73;1e74:1e75;"
    "1e76:1e77;1e78:1e79;1e7a:1e7b;1e7c:1e7d;1e7e:1e7f;1e80:1e81;"
    "1e82:1e83;1e84:1e85;1e86:1e87;1e88:1e89;1e8a:1e8b;1e8c:1e8d;"
    "1e8e:1e8f;1e90:1e91;1e92:1e93;1e94:1e95;1e96:68 331;1e97:74 308;"
    "1e98:77 30a;1e99:79 30a;1e9a:61 2be;1e9b:1e61;1e9e:73 73;"
    "1ea0:1ea1;1ea2:1ea3;1ea4:1ea5;1ea6:1ea7;1ea8:1ea9;1eaa:1eab;"
    "1eac:1ead;1eae:1eaf;1eb0:1eb1;1eb2:1eb3;1eb4:1eb5;1eb6:1eb7;"
    "1eb8:1eb9;1eba:1ebb;1ebc:1ebd;1ebe:1ebf;1ec0:1ec1;1ec2:1ec3;"
    "1ec4:1ec5;1ec6:1ec7;1ec8:1ec9;1eca:1ecb;1ecc:1ecd;1ece:1ecf;"
    "1ed0:1ed1;1ed2:1ed3;1ed4:1ed5;1ed6:1ed7;1ed8:1ed9;1eda:1edb;"
    "1edc:1edd;1ede:1edf;1ee0:1ee1;1ee2:1ee3;1ee4:1ee5;1ee6:1ee7;"
    "1ee8:1ee9;1eea:1eeb;1eec:1eed;1eee:1eef;1ef0:1ef1;1ef2:1ef3;"
    "1ef4:1ef5;1ef6:1ef7;1ef8:1ef9;1efa:1efb;1efc:1efd;1efe:1eff;"
    "1f08:1f00;1f09:1f01;1f0a:1f02;1f0b:1f03;1f0c:1f04;1f0d:1f05;"
    "1f0e:1f06;1f0f:1f07;1f18:1f10;1f19:1f11;1f1a:1f12;1f1b:1f13;"
    "1f1c:1f14;1f1d:1f15;1f28:1f20;1f29:1f21;1f2a:1f22;1f2b:1f23;"
    "1f2c:1f24;1f2d:1f25;1f2e:1f26;1f2f:1f27;1f38:1f30;1f39:1f31;"
    "1f3a:1f32;1f3b:1f33;1f3c:1f34;1f3d:1f35;1f3e:1f36;1f3f:1f37;"
    "1f48:1f40;1f49:1f41;1f4a:1f42;1f4b:1f43;1f4c:1f44;1f4d:1f45;"
    "1f50:3c5 313;1f52:3c5 313 300;1f54:3c5 313 301;1f56:3c5 313 342;"
    "1f59:1f51;1f5b:1f53;1f5d:1f55;1f5f:1f57;1f68:1f60;1f69:1f61;"
    "1f6a:1f62;1f6b:1f63;1f6c:1f64;1f6d:1f65;1f6e:1f66;1f6f:1f67;"
    "1f80:1f00 3b9;1f81:1f01 3b9;1f82:1f02 3b9;1f83:1f03 3b9;"
    "1f84:1f04 3b9;1f85:1f05 3b9;1f86:1f06 3b9;1f87:1f07 3b9;"
    "1f88:1f00 3b9;1f89:1f01 3b9;1f8a:1f02 3b9;1f8b:1f03 3b9;"
    "1f8c:1f04 3b9;1f8d:1f05 3b9;1f8e:1f06 3b9;1f8f:1f07 3b9;"
    "1f90:1f20 3b9;1f91:1f21 3b9;1f92:1f22 3b9;1f93:1f23 3b9;"
    "1f94:1f24 3b9;1f95:1f25 3b9;1f96:1f26 3b9;1f97:1f27 3b9;"
    "1f98:1f20 3b9;1f99:1f21 3b9;1f9a:1f22 3b9;1f9b:1f23 3b9;"
    "1f9c:1f24 3b9;1f9d:1f25 3b9;1f9e:1f26 3b9;1f9f:1f27 3b9;"
    "1fa0:1f60 3b9;1fa1:1f61 3b9;1fa2:1f62 3b9;1fa3:1f63 3b9;"
    "1fa4:1f64 3b9;1fa5:1f65 3b9;1fa6:1f66 3b9;1fa7:1f67 3b9;"
    "1fa8:1f60 3b9;1fa9:1f61 3b9;1faa:1f62 3b9;1fab:1f63 3b9;"
    "1fac:1f64 3b9;1fad:1f65 3b9;1fae:1f66 3b9;1faf:1f67 3b9;"
    "1fb2:1f70 3b9;1fb3:3b1 3b9;1fb4:3ac 3b9;1fb6:3b1 342;"
    "1fb7:3b1 342 3b9;1fb8:1fb0;1fb9:1fb1;1fba:1f70;1fbb:1f71;"
    "1fbc:3b1 3b9;1fbe:3b9;1fc2:1f74 3b9;1fc3:3b7 3b9;1fc4:3ae 3b9;"
    "1fc6:3b7 342;1fc7:3b7 342 3b9;1fc8:1f72;1fc9:1f73;1fca:1f74;"
    "1fcb:1f75;1fcc:3b7 3b9;1fd2:3b9 308 300;1fd3:3b9 308 301;"
    "1fd6:3b9 342;1fd7:3b9 308 342;1fd8:1fd0;1fd9:1fd1;1fda:1f76;"
    "1fdb:1f77;1fe2:3c5 308 300;1fe3:3c5 308 301;1fe4:3c1 313;"
    "1fe6:3c5 342;1fe7:3c5 308 342;1fe8:1fe0;1fe9:1fe1;1fea:1f7a;"
    "1feb:1f7b;1fec:1fe5;1ff2:1f7c 3b9;1ff3:3c9 3b9;1ff4:3ce 3b9;"
    "1ff6:3c9 342;1ff7:3c9 342 3b9;1ff8:1f78;1ff9:1f79;1ffa:1f7c;"
    "1ffb:1f7d;1ffc:3c9 3b9;2126:3c9;212a:6b;212b:e5;2132:214e;"
    "2160:2170;2161:2171;2162:2172;2163:2173;2164:2174;2165:2175;"
    "2166:2176;2167:2177;2168:2178;2169:2179;216a:217a;216b:217b;"
    "216c:217c;216d:217d;216e:217e;216f:217f;2183:2184;24b6:24d0;"
    "24b7:24d1;24b8:24d2;24b9:24d3;24ba:24d4;24bb:24d5;24bc:24d6;"
    "24bd:24d7;24be:24d8;24bf:24d9;24c0:24da;24c1:24db;24c2:24dc;"
    "24c3:24dd;24c4:24de;24c5:24df;24c6:24e0;24c7:24e1;24c8:24e2;"
    "24c9:24e3;24ca:24e4;24cb:24e5;24cc:24e6;24cd:24e7;24ce:24e8;"
    "24cf:24e9;2c00:2c30;2c01:2c31;2c02:2c32;2c03:2c33;2c04:2c34;"
    "2c05:2c35;2c06:2c36;2c07:2c37;2c08:2c38;2c09:2c39;2c0a:2c3a;"
    "2c0b:2c3b;2c0c:2c3c;2c0d:2c3d;2c0e:2c3e;2c0f:2c3f;2c10:2c40;"
    "2c11:2c41;2c12:2c42;2c13:2c43;2c14:2c44;2c15:2c45;2c16:2c46;"
    "2c17:2c47;2c18:2c48;2c19:2c49;2c1a:2c4a;2c1b:2c4b;2c1c:2c4c;"
    "2c1d:2c4d;2c1e:2c4e;2c1f:2c4f;2c20:2c50;2c21:2c51;2c22:2c52;"
    "2c23:2c53;2c24:2c54;2c25:2c55;2c26:2c56;2c27:2c57;2c28:2c58;"
    "2c29:2c59;2c2a:2c5a;2c2b:2c5b;2c2c:2c5c;2c2d:2c5d;2c2e:2c5e;"
    "2c2f:2c5f;2c60:2c61;2c62:26b;2c63:1d7d;2c64:27d;2c67:2c68;"
    "2c69:2c6a;2c6b:2c6c;2c6d:251;2c6e:271;2c6f:250;2c70:252;"
    "2c72:2c73;2c75:2c76;2c7e:23f;2c7f:240;2c80:2c81;2c82:2c83;"
    "2c84:2c85;2c86:2c87;2c88:2c89;2c8a:2c8b;2c8c:2c8d;2c8e:2c8f;"
    "2c90:2c91;2c92:2c93;2c94:2c95;2c96:2c97;2c98:2c99;2c9a:2c9b;"
    "2c9c:2c9d;2c9e:2c9f;2ca0:2ca1;2ca2:2ca3;2ca4:2ca5;2ca6:2ca7;"
    "2ca8:2ca9;2caa:2cab;2cac:2cad;2cae:2caf;2cb0:2cb1;2cb2:2cb3;"
    "2cb4:2cb5;2cb6:2cb7;2cb8:2cb9;2cba:2cbb;2cbc:2cbd;2cbe:2cbf;"
    "2cc0:2cc1;2cc2:2cc3;2cc4:2cc5;2cc6:2cc7;2cc8:2cc9;2cca:2ccb;"
    "2ccc:2ccd;2cce:2ccf;2cd0:2cd1;2cd2:2cd3;2cd4:2cd5;2cd6:2cd7;"
    "2cd8:2cd9;2cda:2cdb;2cdc:2cdd;2cde:2cdf;2ce0:2ce1;2ce2:2ce3;"
    "2ceb:2cec;2ced:2cee;2cf2:2cf3;a640:a641;a642:a643;a644:a645;"
    "a646:a647;a648:a649;a64a:a64b;a64c:a64d;a64e:a64f;a650:a651;"
    "a652:a653;a654:a655;a656:a657;a658:a659;a65a:a65b;a65c:a65d;"
    "a65e:a65f;a660:a661;a662:a663;a664:a665;a666:a667;a668:a669;"
    "a66a:a66b;a66c:a66d;a680:a681;a682:a683;a684:a685;a686:a687;"
    "a688:a689;a68a:a68b;a68c:a68d;a68e:a68f;a690:a691;a692:a693;"
    "a694:a695;a696:a697;a698:a699;a69a:a69b;a722:a723;a724:a725;"
    "a726:a727;a728:a729;a72a:a72b;a72c:a72d;a72e:a72f;a732:a733;"
    "a734:a735;a736:a737;a738:a739;a73a:a73b;a73c:a73d;a73e:a73f;"
    "a740:a741;a742:a743;a744:a745;a746:a747;a748:a749;a74a:a74b;"
    "a74c:a74d;a74e:a74f;a750:a751;a752:a753;a754:a755;a756:a757;"
    "a758:a759;a75a:a75b;a75c:a75d;a75e:a75f;a760:a761;a762:a763;"
    "a764:a765;a766:a767;a768:a769;a76a:a76b;a76c:a76d;a76e:a76f;"
    "a779:a77a;a77b:a77c;a77d:1d79;a77e:a77f;a780:a781;a782:a783;"
    "a784:a785;a786:a787;a78b:a78c;a78d:265;a790:a791;a792:a793;"
    "a796:a797;a798:a799;a79a:a79b;a79c:a79d;a79e:a79f;a7a0:a7a1;"
    "a7a2:a7a3;a7a4:a7a5;a7a6:a7a7;a7a8:a7a9;a7aa:266;a7ab:25c;"
    "a7ac:261;a7ad:26c;a7ae:26a;a7b0:29e;a7b1:287;a7b2:29d;a7b3:ab53;"
    "a7b4:a7b5;a7b6:a7b7;a7b8:a7b9;a7ba:a7bb;a7bc:a7bd;a7be:a7bf;"
    "a7c0:a7c1;a7c2:a7c3;a7c4:a794;a7c5:282;a7c6:1d8e;a7c7:a7c8;"
    "a7c9:a7ca;a7cb:264;a7cc:a7cd;a7ce:a7cf;a7d0:a7d1;a7d2:a7d3;"
    "a7d4:a7d5;a7d6:a7d7;a7d8:a7d9;a7da:a7db;a7dc:19b;a7f5:a7f6;"
    "ab70:13a0;ab71:13a1;ab72:13a2;ab73:13a3;ab74:13a4;ab75:13a5;"
    "ab76:13a6;ab77:13a7;ab78:13a8;ab79:13a9;ab7a:13aa;ab7b:13ab;"
    "ab7c:13ac;ab7d:13ad;ab7e:13ae;ab7f:13af;ab80:13b0;ab81:13b1;"
    "ab82:13b2;ab83:13b3;ab84:13b4;ab85:13b5;ab86:13b6;ab87:13b7;"
    "ab88:13b8;ab89:13b9;ab8a:13ba;ab8b:13bb;ab8c:13bc;ab8d:13bd;"
    "ab8e:13be;ab8f:13bf;ab90:13c0;ab91:13c1;ab92:13c2;ab93:13c3;"
    "ab94:13c4;ab95:13c5;ab96:13c6;ab97:13c7;ab98:13c8;ab99:13c9;"
    "ab9a:13ca;ab9b:13cb;ab9c:13cc;ab9d:13cd;ab9e:13ce;ab9f:13cf;"
    "aba0:13d0;aba1:13d1;aba2:13d2;aba3:13d3;aba4:13d4;aba5:13d5;"
    "aba6:13d6;aba7:13d7;aba8:13d8;aba9:13d9;abaa:13da;abab:13db;"
    "abac:13dc;abad:13dd;abae:13de;abaf:13df;abb0:13e0;abb1:13e1;"
    "abb2:13e2;abb3:13e3;abb4:13e4;abb5:13e5;abb6:13e6;abb7:13e7;"
    "abb8:13e8;abb9:13e9;abba:13ea;abbb:13eb;abbc:13ec;abbd:13ed;"
    "abbe:13ee;abbf:13ef;fb00:66 66;fb01:66 69;fb02:66 6c;"
    "fb03:66 66 69;fb04:66 66 6c;fb05:73 74;fb06:73 74;fb13:574 576;"
    "fb14:574 565;fb15:574 56b;fb16:57e 576;fb17:574 56d;ff21:ff41;"
    "ff22:ff42;ff23:ff43;ff24:ff44;ff25:ff45;ff26:ff46;ff27:ff47;"
    "ff28:ff48;ff29:ff49;ff2a:ff4a;ff2b:ff4b;ff2c:ff4c;ff2d:ff4d;"
    "ff2e:ff4e;ff2f:ff4f;ff30:ff50;ff31:ff51;ff32:ff52;ff33:ff53;"
    "ff34:ff54;ff35:ff55;ff36:ff56;ff37:ff57;ff38:ff58;ff39:ff59;"
    "ff3a:ff5a;10400:10428;10401:10429;10402:1042a;10403:1042b;"
    "10404:1042c;10405:1042d;10406:1042e;10407:1042f;10408:10430;"
    "10409:10431;1040a:10432;1040b:10433;1040c:10434;1040d:10435;"
    "1040e:10436;1040f:10437;10410:10438;10411:10439;10412:1043a;"
    "10413:1043b;10414:1043c;10415:1043d;10416:1043e;10417:1043f;"
    "10418:10440;10419:10441;1041a:10442;1041b:10443;1041c:10444;"
    "1041d:10445;1041e:10446;1041f:10447;10420:10448;10421:10449;"
    "10422:1044a;10423:1044b;10424:1044c;10425:1044d;10426:1044e;"
    "10427:1044f;104b0:104d8;104b1:104d9;104b2:104da;104b3:104db;"
    "104b4:104dc;104b5:104dd;104b6:104de;104b7:104df;104b8:104e0;"
    "104b9:104e1;104ba:104e2;104bb:104e3;104bc:104e4;104bd:104e5;"
    "104be:104e6;104bf:104e7;104c0:104e8;104c1:104e9;104c2:104ea;"
    "104c3:104eb;104c4:104ec;104c5:104ed;104c6:104ee;104c7:104ef;"
    "104c8:104f0;104c9:104f1;104ca:104f2;104cb:104f3;104cc:104f4;"
    "104cd:104f5;104ce:104f6;104cf:104f7;104d0:104f8;104d1:104f9;"
    "104d2:104fa;104d3:104fb;10570:10597;10571:10598;10572:10599;"
    "10573:1059a;10574:1059b;10575:1059c;10576:1059d;10577:1059e;"
    "10578:1059f;10579:105a0;1057a:105a1;1057c:105a3;1057d:105a4;"
    "1057e:105a5;1057f:105a6;10580:105a7;10581:105a8;10582:105a9;"
    "10583:105aa;10584:105ab;10585:105ac;10586:105ad;10587:105ae;"
    "10588:105af;10589:105b0;1058a:105b1;1058c:105b3;1058d:105b4;"
    "1058e:105b5;1058f:105b6;10590:105b7;10591:105b8;10592:105b9;"
    "10594:105bb;10595:105bc;10c80:10cc0;10c81:10cc1;10c82:10cc2;"
    "10c83:10cc3;10c84:10cc4;10c85:10cc5;10c86:10cc6;10c87:10cc7;"
    "10c88:10cc8;10c89:10cc9;10c8a:10cca;10c8b:10ccb;10c8c:10ccc;"
    "10c8d:10ccd;10c8e:10cce;10c8f:10ccf;10c90:10cd0;10c91:10cd1;"
    "10c92:10cd2;10c93:10cd3;10c94:10cd4;10c95:10cd5;10c96:10cd6;"
    "10c97:10cd7;10c98:10cd8;10c99:10cd9;10c9a:10cda;10c9b:10cdb;"
    "10c9c:10cdc;10c9d:10cdd;10c9e:10cde;10c9f:10cdf;10ca0:10ce0;"
    "10ca1:10ce1;10ca2:10ce2;10ca3:10ce3;10ca4:10ce4;10ca5:10ce5;"
    "10ca6:10ce6;10ca7:10ce7;10ca8:10ce8;10ca9:10ce9;10caa:10cea;"
    "10cab:10ceb;10cac:10cec;10cad:10ced;10cae:10cee;10caf:10cef;"
    "10cb0:10cf0;10cb1:10cf1;10cb2:10cf2;10d50:10d70;10d51:10d71;"
    "10d52:10d72;10d53:10d73;10d54:10d74;10d55:10d75;10d56:10d76;"
    "10d57:10d77;10d58:10d78;10d59:10d79;10d5a:10d7a;10d5b:10d7b;"
    "10d5c:10d7c;10d5d:10d7d;10d5e:10d7e;10d5f:10d7f;10d60:10d80;"
    "10d61:10d81;10d62:10d82;10d63:10d83;10d64:10d84;10d65:10d85;"
    "118a0:118c0;118a1:118c1;118a2:118c2;118a3:118c3;118a4:118c4;"
    "118a5:118c5;118a6:118c6;118a7:118c7;118a8:118c8;118a9:118c9;"
    "118aa:118ca;118ab:118cb;118ac:118cc;118ad:118cd;118ae:118ce;"
    "118af:118cf;118b0:118d0;118b1:118d1;118b2:118d2;118b3:118d3;"
    "118b4:118d4;118b5:118d5;118b6:118d6;118b7:118d7;118b8:118d8;"
    "118b9:118d9;118ba:118da;118bb:118db;118bc:118dc;118bd:118dd;"
    "118be:118de;118bf:118df;16e40:16e60;16e41:16e61;16e42:16e62;"
    "16e43:16e63;16e44:16e64;16e45:16e65;16e46:16e66;16e47:16e67;"
    "16e48:16e68;16e49:16e69;16e4a:16e6a;16e4b:16e6b;16e4c:16e6c;"
    "16e4d:16e6d;16e4e:16e6e;16e4f:16e6f;16e50:16e70;16e51:16e71;"
    "16e52:16e72;16e53:16e73;16e54:16e74;16e55:16e75;16e56:16e76;"
    "16e57:16e77;16e58:16e78;16e59:16e79;16e5a:16e7a;16e5b:16e7b;"
    "16e5c:16e7c;16e5d:16e7d;16e5e:16e7e;16e5f:16e7f;16ea0:16ebb;"
    "16ea1:16ebc;16ea2:16ebd;16ea3:16ebe;16ea4:16ebf;16ea5:16ec0;"
    "16ea6:16ec1;16ea7:16ec2;16ea8:16ec3;16ea9:16ec4;16eaa:16ec5;"
    "16eab:16ec6;16eac:16ec7;16ead:16ec8;16eae:16ec9;16eaf:16eca;"
    "16eb0:16ecb;16eb1:16ecc;16eb2:16ecd;16eb3:16ece;16eb4:16ecf;"
    "16eb5:16ed0;16eb6:16ed1;16eb7:16ed2;16eb8:16ed3;1e900:1e922;"
    "1e901:1e923;1e902:1e924;1e903:1e925;1e904:1e926;1e905:1e927;"
    "1e906:1e928;1e907:1e929;1e908:1e92a;1e909:1e92b;1e90a:1e92c;"
    "1e90b:1e92d;1e90c:1e92e;1e90d:1e92f;1e90e:1e930;1e90f:1e931;"
    "1e910:1e932;1e911:1e933;1e912:1e934;1e913:1e935;1e914:1e936;"
    "1e915:1e937;1e916:1e938;1e917:1e939;1e918:1e93a;1e919:1e93b;"
    "1e91a:1e93c;1e91b:1e93d;1e91c:1e93e;1e91d:1e93f;1e91e:1e940;"
    "1e91f:1e941;1e920:1e942;1e921:1e943"
>>).

%% The text with each code point replaced by its full case folding.
text_case_fold(Text) ->
    Folds =
        case persistent_term:get(lawspec_beam_case_fold, undefined) of
            undefined ->
                Table = case_fold_points(),
                persistent_term:put(lawspec_beam_case_fold, Table),
                Table;
            Table ->
                Table
        end,
    <<<<(maps:get(C, Folds, <<C/utf8>>))/binary>> || <<C/utf8>> <= Text>>.

case_fold_points() ->
    maps:from_list([
        case_fold_entry(binary:split(Entry, <<":">>))
     || Entry <- binary:split(?CASE_FOLD_TABLE, <<";">>, [global])
    ]).

case_fold_entry([Key, Folded]) ->
    {binary_to_integer(Key, 16), <<
        <<(binary_to_integer(Point, 16))/utf8>>
     || Point <- binary:split(Folded, <<" ">>, [global])
    >>}.

text_words(Text) -> text_words(Text, <<>>, []).

text_words(<<C/utf8, Rest/binary>>, Word, Words) ->
    case text_white_space(C) of
        true when Word =:= <<>> -> text_words(Rest, <<>>, Words);
        true -> text_words(Rest, <<>>, [Word | Words]);
        false -> text_words(Rest, <<Word/binary, C/utf8>>, Words)
    end;
text_words(<<>>, <<>>, Words) ->
    lists:reverse(Words);
text_words(<<>>, Word, Words) ->
    lists:reverse([Word | Words]).

%% The pieces between line feeds, without a last empty piece.
text_lines(Text) ->
    Pieces = binary:split(Text, <<"\n">>, [global]),
    case lists:last(Pieces) of
        <<>> -> lists:droplast(Pieces);
        _ -> Pieces
    end.

sequence_items(X, _) when is_list(X) -> X;
sequence_items(X, <<"Text">>) when is_binary(X) -> unicode:characters_to_list(X);
sequence_items(X, _) when is_binary(X) -> binary_to_list(X).
sequence_like(X, _, Items) when is_list(X) -> Items;
sequence_like(_, <<"Text">>, Items) -> unicode:characters_to_binary(Items);
sequence_like(_, _, Items) -> list_to_binary(Items).
clamp(N, Lo, _) when N < Lo -> Lo;
clamp(N, _, Hi) when N > Hi -> Hi;
clamp(N, _, _) -> N.

new_symbol(Description) -> {ls_symbol, make_ref(), validate(Description, <<"Text">>, 64)}.
text(Units) -> unicode:characters_to_binary(checked_units(<<"Text">>, Units)).
checked_units(Kind, Units) when is_list(Units) -> [unit(Kind, U) || U <- Units].
unit(Kind, N) when is_integer(N), N >= 0 ->
    Valid =
        case Kind of
            <<"Bytes">> -> N =< 255;
            <<"CodeUnit16">> -> N =< 65535;
            <<"Utf16Text">> -> N =< 65535;
            <<"CodePoint">> -> N =< 1114111;
            <<"CodePointText">> -> N =< 1114111;
            _ -> N =< 1114111 andalso (N < 55296 orelse N > 57343)
        end,
    require(Valid, {invalid_character, Kind}),
    N;
unit(Kind, _) ->
    fail({invalid_character, Kind}).
require(true, _) -> ok;
require(false, Reason) -> fail(Reason).
fail(Reason) -> erlang:error({lawspec, Reason}).

%% BLAKE3 (the BLAKE3 specification, section 2) with its default 32-byte
%% output: the hash, the keyed hash and key derivation, written from the
%% specification and its reference implementation (CC0 1.0 or Apache-2.0).
%% OTP's crypto has no BLAKE3. One process, no SIMD; the official test
%% vectors check every mode (the contracts-digest acceptance suite).
%% Source: https://github.com/BLAKE3-team/BLAKE3, vectors at commit
%% ae3e8e6b3a5ae3190ca5d62820789b17886a0038; CC0 1.0 or Apache-2.0. ref:DEC-blake3-port
-define(BLAKE3_IV,
    {16#6a09e667, 16#bb67ae85, 16#3c6ef372, 16#a54ff53a, 16#510e527f, 16#9b05688c, 16#1f83d9ab,
        16#5be0cd19}
).
-define(BLAKE3_CHUNK_START, 1).
-define(BLAKE3_CHUNK_END, 2).
-define(BLAKE3_PARENT, 4).
-define(BLAKE3_ROOT, 8).
-define(BLAKE3_KEYED_HASH, 16).
-define(BLAKE3_DERIVE_KEY_CONTEXT, 32).
-define(BLAKE3_DERIVE_KEY_MATERIAL, 64).
-define(WORD, 16#ffffffff).

%% @doc The 32-byte BLAKE3 hash of some bytes: LawSpec's blake3.
blake3(Data) -> blake3_digest(?BLAKE3_IV, 0, Data).

%% @doc The 32-byte BLAKE3 keyed hash of some bytes under a key of 32 bytes:
%% LawSpec's blake3Keyed.
blake3_keyed(Key, Data) when byte_size(Key) =:= 32 ->
    blake3_digest(blake3_key(Key), ?BLAKE3_KEYED_HASH, Data);
blake3_keyed(_, _) ->
    erlang:error({lawspec, <<"blake3Keyed: the key is 32 bytes">>}).

%% @doc The 32 bytes BLAKE3 derives from some key material in a context,
%% which is a text: LawSpec's blake3DeriveKey.
blake3_derive_key(Context, Material) ->
    ContextKey = blake3_digest(?BLAKE3_IV, ?BLAKE3_DERIVE_KEY_CONTEXT, Context),
    blake3_digest(blake3_key(ContextKey), ?BLAKE3_DERIVE_KEY_MATERIAL, Material).

blake3_key(
    <<A:32/little, B:32/little, C:32/little, D:32/little, E:32/little, F:32/little, G:32/little,
        H:32/little>>
) ->
    {A, B, C, D, E, F, G, H}.

%% The output from a key of eight words and a mode's flag: the initial value
%% and no flag hash, a key and KEYED_HASH hash under the key, and the two
%% DERIVE_KEY flags derive a key. The chunks are merged as the reference
%% implementation merges them: a stack of subtree chaining values, one
%% subtree closed per trailing zero of the chunk count.
blake3_digest(Key, Mode, Data) ->
    Root = blake3_chunks(Key, Mode, Data, 0, []),
    <<<<Word:32/little>> || Word <- tuple_to_list(Root)>>.

blake3_chunks(Key, Mode, <<Chunk:1024/binary, Rest/binary>>, Index, Stack) when Rest =/= <<>> ->
    Cv = blake3_chunk(Key, Mode, Chunk, Index, 0),
    blake3_chunks(Key, Mode, Rest, Index + 1, blake3_merge(Key, Mode, Stack, Cv, Index + 1));
blake3_chunks(Key, Mode, Last, Index, []) ->
    blake3_chunk(Key, Mode, Last, Index, ?BLAKE3_ROOT);
blake3_chunks(Key, Mode, Last, Index, Stack) ->
    blake3_finish(Key, Mode, Stack, blake3_chunk(Key, Mode, Last, Index, 0)).

blake3_merge(Key, Mode, [Left | Below], Cv, Total) when Total rem 2 =:= 0 ->
    blake3_merge(Key, Mode, Below, blake3_parent(Key, Mode, Left, Cv, 0), Total div 2);
blake3_merge(_, _, Stack, Cv, _) ->
    [Cv | Stack].

blake3_finish(Key, Mode, [Left], Cv) ->
    blake3_parent(Key, Mode, Left, Cv, ?BLAKE3_ROOT);
blake3_finish(Key, Mode, [Left | Below], Cv) ->
    blake3_finish(Key, Mode, Below, blake3_parent(Key, Mode, Left, Cv, 0)).

blake3_parent(Key, Mode, Left, Right, Flags) ->
    Block = list_to_tuple(tuple_to_list(Left) ++ tuple_to_list(Right)),
    blake3_compress(Key, Block, 0, 64, Mode bor ?BLAKE3_PARENT bor Flags).

%% A chunk's chaining value; its last block carries the extra flags.
blake3_chunk(Key, Mode, Chunk, Index, Last) ->
    blake3_blocks(Key, Mode, Chunk, Index, Mode bor ?BLAKE3_CHUNK_START, Last).

blake3_blocks(Cv, Mode, <<Block:64/binary, Rest/binary>>, Index, Flags, Last) when Rest =/= <<>> ->
    Next = blake3_compress(Cv, blake3_words(Block), Index, 64, Flags),
    blake3_blocks(Next, Mode, Rest, Index, Mode, Last);
blake3_blocks(Cv, _, Block, Index, Flags, Last) ->
    Padded = <<Block/binary, 0:((64 - byte_size(Block)) * 8)>>,
    blake3_compress(
        Cv, blake3_words(Padded), Index, byte_size(Block), Flags bor ?BLAKE3_CHUNK_END bor Last
    ).

blake3_words(Block) ->
    list_to_tuple([Word || <<Word:32/little>> <= Block]).

%% The first eight words of BLAKE3's compression: a chaining value.
blake3_compress(Cv, Block, Counter, Length, Flags) ->
    {I0, I1, I2, I3, _, _, _, _} = ?BLAKE3_IV,
    State0 = list_to_tuple(
        tuple_to_list(Cv) ++
            [I0, I1, I2, I3, Counter band ?WORD, (Counter bsr 32) band ?WORD, Length, Flags]
    ),
    State = blake3_rounds(State0, Block, 7),
    list_to_tuple([element(I, State) bxor element(I + 8, State) || I <- lists:seq(1, 8)]).

blake3_rounds(State, _, 0) ->
    State;
blake3_rounds(S0, M, Rounds) ->
    S1 = blake3_mix(S0, 1, 5, 9, 13, element(1, M), element(2, M)),
    S2 = blake3_mix(S1, 2, 6, 10, 14, element(3, M), element(4, M)),
    S3 = blake3_mix(S2, 3, 7, 11, 15, element(5, M), element(6, M)),
    S4 = blake3_mix(S3, 4, 8, 12, 16, element(7, M), element(8, M)),
    S5 = blake3_mix(S4, 1, 6, 11, 16, element(9, M), element(10, M)),
    S6 = blake3_mix(S5, 2, 7, 12, 13, element(11, M), element(12, M)),
    S7 = blake3_mix(S6, 3, 8, 9, 14, element(13, M), element(14, M)),
    S8 = blake3_mix(S7, 4, 5, 10, 15, element(15, M), element(16, M)),
    Next = list_to_tuple([
        element(From, M)
     || From <- [3, 7, 4, 11, 8, 1, 5, 14, 2, 12, 13, 6, 10, 15, 16, 9]
    ]),
    blake3_rounds(S8, Next, Rounds - 1).

blake3_mix(State, A, B, C, D, X, Y) ->
    A1 = (element(A, State) + element(B, State) + X) band ?WORD,
    D1 = blake3_rotate(element(D, State) bxor A1, 16),
    C1 = (element(C, State) + D1) band ?WORD,
    B1 = blake3_rotate(element(B, State) bxor C1, 12),
    A2 = (A1 + B1 + Y) band ?WORD,
    D2 = blake3_rotate(D1 bxor A2, 8),
    C2 = (C1 + D2) band ?WORD,
    B2 = blake3_rotate(B1 bxor C2, 7),
    setelement(A, setelement(B, setelement(C, setelement(D, State, D2), C2), B2), A2).

blake3_rotate(Value, Count) ->
    ((Value bsr Count) bor (Value bsl (32 - Count))) band ?WORD.
