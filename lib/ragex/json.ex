defmodule Ragex.JSON do
  @moduledoc """
  JSON encoding and decoding backed by OTP's `:json` module.

  Provides Elixir-friendly defaults on top of `:json`:
  - `nil` encodes as JSON `null` and decodes back to `nil`
  - `DateTime`, `NaiveDateTime`, `Date`, and `Time` structs encode as ISO 8601 strings
  - `pretty: true` formats output via `:json.format/2`
  - `keys: :atoms` / `keys: :atoms!` converts object keys during decoding
  """

  @doc """
  Encodes a term into a JSON binary, raising on failure.

  ## Options

  - `:pretty` - when `true`, formats the JSON with indentation (default: `false`)
  """
  @spec encode!(term(), keyword()) :: binary()
  def encode!(term, opts \\ []) do
    if Keyword.get(opts, :pretty, false) do
      term |> :json.format(&format_value/3) |> IO.iodata_to_binary()
    else
      term |> :json.encode(&encode_value/2) |> IO.iodata_to_binary()
    end
  end

  @doc """
  Encodes a term into a JSON binary, returning `{:ok, binary}` or `{:error, reason}`.
  """
  @spec encode(term(), keyword()) :: {:ok, binary()} | {:error, term()}
  def encode(term, opts \\ []) do
    {:ok, encode!(term, opts)}
  rescue
    e -> {:error, e}
  catch
    _, reason -> {:error, reason}
  end

  @doc """
  Decodes a JSON binary into Elixir terms, raising on failure.

  ## Options

  - `:keys` - `:strings` (default), `:atoms`, or `:atoms!`
  """
  @spec decode!(binary(), keyword()) :: term()
  def decode!(binary, opts \\ []) when is_binary(binary) do
    decoders =
      case Keyword.get(opts, :keys, :strings) do
        :atoms ->
          %{
            null: nil,
            object_push: fn k, v, acc -> [{String.to_atom(k), v} | acc] end
          }

        :atoms! ->
          %{
            null: nil,
            object_push: fn k, v, acc -> [{String.to_existing_atom(k), v} | acc] end
          }

        _ ->
          %{null: nil}
      end

    {value, :ok, _rest} = :json.decode(binary, :ok, decoders)
    value
  end

  @doc """
  Decodes a JSON binary into Elixir terms, returning `{:ok, term}` or `{:error, reason}`.
  """
  @spec decode(binary(), keyword()) :: {:ok, term()} | {:error, term()}
  def decode(binary, opts \\ []) when is_binary(binary) do
    {:ok, decode!(binary, opts)}
  rescue
    e -> {:error, e}
  catch
    _, reason -> {:error, reason}
  end

  defp encode_value(nil, _encoder), do: "null"
  defp encode_value(%DateTime{} = dt, _encoder), do: :json.encode_binary(DateTime.to_iso8601(dt))

  defp encode_value(%NaiveDateTime{} = dt, _encoder),
    do: :json.encode_binary(NaiveDateTime.to_iso8601(dt))

  defp encode_value(%Date{} = d, _encoder), do: :json.encode_binary(Date.to_iso8601(d))
  defp encode_value(%Time{} = t, _encoder), do: :json.encode_binary(Time.to_iso8601(t))
  defp encode_value(other, encoder), do: :json.encode_value(other, encoder)

  defp format_value(nil, _encoder, _state), do: "null"

  defp format_value(%DateTime{} = dt, _encoder, _state),
    do: :json.encode_binary(DateTime.to_iso8601(dt))

  defp format_value(%NaiveDateTime{} = dt, _encoder, _state),
    do: :json.encode_binary(NaiveDateTime.to_iso8601(dt))

  defp format_value(%Date{} = d, _encoder, _state), do: :json.encode_binary(Date.to_iso8601(d))
  defp format_value(%Time{} = t, _encoder, _state), do: :json.encode_binary(Time.to_iso8601(t))
  defp format_value(other, encoder, state), do: :json.format_value(other, encoder, state)
end
