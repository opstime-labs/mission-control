namespace MissionControl.Tests;

using System.Net;
using System.Text.Json;
using MissionControl.Api;
using Microsoft.AspNetCore.Http.HttpResults;
using Microsoft.AspNetCore.Mvc.Testing;
using Xunit;

public class MissionControlApiTests : IClassFixture<WebApplicationFactory<Program>>
{
    private readonly HttpClient _client;

    public MissionControlApiTests(WebApplicationFactory<Program> factory)
    {
        ArgumentNullException.ThrowIfNull(factory);
        _client = factory.CreateClient();
    }

    [Fact]
    public async Task GetHealthReturnsOkWithStructuredJson()
    {
        // Act
        var response = await _client.GetAsync(new Uri("/health", UriKind.Relative));

        // Assert
        Assert.Equal(HttpStatusCode.OK, response.StatusCode);
        Assert.Equal("application/json", response.Content.Headers.ContentType?.MediaType);

        var content = await response.Content.ReadAsStringAsync();
        using var jsonDoc = JsonDocument.Parse(content);
        var root = jsonDoc.RootElement;

        Assert.Equal("Healthy", root.GetProperty("status").GetString());
        Assert.True(root.TryGetProperty("durationMs", out _));
        Assert.True(root.TryGetProperty("entries", out var entries));
        Assert.True(entries.GetArrayLength() > 0);
    }

    [Fact]
    public async Task GetHealthzReturnsOkWithHealthyStatus()
    {
        // Act
        var response = await _client.GetAsync(new Uri("/healthz", UriKind.Relative));

        // Assert
        Assert.Equal(HttpStatusCode.OK, response.StatusCode);

        var content = await response.Content.ReadAsStringAsync();
        using var jsonDoc = JsonDocument.Parse(content);
        Assert.Equal("Healthy", jsonDoc.RootElement.GetProperty("status").GetString());
    }

    [Fact]
    public async Task GetWeatherForecastReturnsFiveTelemetryItems()
    {
        // Act
        var response = await _client.GetAsync(new Uri("/weatherforecast", UriKind.Relative));

        // Assert
        Assert.Equal(HttpStatusCode.OK, response.StatusCode);

        var content = await response.Content.ReadAsStringAsync();
        using var jsonDoc = JsonDocument.Parse(content);
        Assert.Equal(JsonValueKind.Array, jsonDoc.RootElement.ValueKind);
        Assert.Equal(5, jsonDoc.RootElement.GetArrayLength());

        var firstItem = jsonDoc.RootElement[0];
        Assert.True(firstItem.TryGetProperty("temperatureC", out _));
        Assert.True(firstItem.TryGetProperty("status", out var statusProp));
        Assert.False(string.IsNullOrEmpty(statusProp.GetString()));
    }

    [Fact]
    public async Task GetSensorHealthReturnsOkWithTelemetryPayload()
    {
        var response = await _client.GetAsync(new Uri("/api/sensors/health", UriKind.Relative));

        Assert.Equal(HttpStatusCode.OK, response.StatusCode);

        using var doc = JsonDocument.Parse(await response.Content.ReadAsStringAsync());
        var root = doc.RootElement;

        Assert.Equal("Healthy", root.GetProperty("status").GetString());
        Assert.False(root.GetProperty("hardwarePresent").GetBoolean());
        Assert.Equal("/dev/i2c-1", root.GetProperty("deviceBus").GetString());
        Assert.True(root.GetProperty("sequenceId").GetUInt32() >= 1);
        Assert.Equal(42.5, root.GetProperty("temperatureC").GetDouble(), precision: 1);
        Assert.Equal(3.3, root.GetProperty("busVoltageV").GetDouble(), precision: 1);
    }

    [Fact]
    public async Task GetSensorTelemetryReturnsJsonWrittenByTheNativeLibrary()
    {
        var response = await _client.GetAsync(new Uri("/api/sensors/telemetry", UriKind.Relative));

        Assert.Equal(HttpStatusCode.OK, response.StatusCode);
        Assert.Equal("application/json", response.Content.Headers.ContentType?.MediaType);

        using var doc = JsonDocument.Parse(await response.Content.ReadAsStringAsync());
        var root = doc.RootElement;

        Assert.True(root.GetProperty("sequenceId").GetUInt32() >= 1);
        Assert.Equal(42.5, root.GetProperty("temperatureC").GetDouble(), precision: 3);
        Assert.Equal(3.3, root.GetProperty("busVoltageV").GetDouble(), precision: 3);
        Assert.False(root.GetProperty("hardwarePresent").GetBoolean());
    }

    [Fact]
    public void TelemetryIsUnavailableWhenTheNativeLibraryRefuses()
    {
        // Too small for the JSON: the C library must refuse, not write a cut-off text.
        byte[]? json = NativeSensorHal.ReadJson("/dev/i2c-1", 1, bufferSize: 8);

        Assert.Null(json);
        var problem = Assert.IsType<ProblemHttpResult>(SensorResponses.Telemetry(json));
        Assert.Equal(503, problem.StatusCode);
    }

    [Theory]
    [InlineData("/health")]
    [InlineData("/healthz")]
    [InlineData("/weatherforecast")]
    [InlineData("/api/sensors/health")]
    [InlineData("/api/sensors/telemetry")]
    [InlineData("/no-such-path")]
    public async Task EveryResponseHasSecurityHeaders(string path)
    {
        var response = await _client.GetAsync(new Uri(path, UriKind.Relative));

        Assert.True(response.Headers.TryGetValues("X-Content-Type-Options", out var contentTypeOptions));
        Assert.Equal("nosniff", Assert.Single(contentTypeOptions));
        Assert.True(response.Headers.TryGetValues("Cross-Origin-Resource-Policy", out var resourcePolicy));
        Assert.Equal("same-origin", Assert.Single(resourcePolicy));
    }
}
