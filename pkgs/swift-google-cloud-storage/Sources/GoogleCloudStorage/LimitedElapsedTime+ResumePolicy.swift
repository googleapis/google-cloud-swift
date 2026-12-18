// Copyright 2026 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

@_spi(GoogleCloudInternal) public import GoogleGax

extension LimitedElapsedTime: ResumePolicy where P: ResumePolicy {
  public typealias Details = P.Details

  /// Evaluates an error against the inner policy and enforces the elapsed-time deadline.
  public func onError(state: ResumeState<Details>, error: RequestError) -> ResumeResult {
    switch _inner.onError(state: state, error: error) {
    case .permanent(let e):
      return .permanent(e)
    case .exhausted(let e):
      return .exhausted(e)
    case .resume(let e):
      let now = StorageClockContext.current?.now() ?? ContinuousClock.now
      if now >= state.start + _maximumDuration {
        return .exhausted(
          .exhausted(.elapsedTime(maximumDuration: _maximumDuration, underlyingError: e)))
      }
      return .resume(e)
    }
  }

  /// Forwards progress tracking to the inner policy without modifying ``ResumeState/start``.
  public func onProgress(state: inout ResumeState<Details>) {
    _inner.onProgress(state: &state)
  }

  /// Returns the minimum of the remaining time until `_maximumDuration` and the inner policy's remaining time.
  public func remainingTime(state: ResumeState<Details>) -> Duration? {
    let deadline = state.start + _maximumDuration
    let now = StorageClockContext.current?.now() ?? ContinuousClock.now
    let remaining = now < deadline ? (deadline - now) : .zero
    if let innerRemaining = _inner.remainingTime(state: state) {
      return min(remaining, innerRemaining)
    }
    return remaining
  }
}

extension ResumePolicy {
  /// Decorates a ``ResumePolicy`` to cap the total wall-clock elapsed time of the transfer.
  ///
  /// Once elapsed time from ``ResumeState/start`` reaches `maximumDuration`, further resume
  /// attempts stop and fail with `GoogleGax.RequestError.exhausted(.elapsedTime(...))` (wrapped in
  /// ``ReadObjectError`` or ``WriteObjectError`` by transfer operations). See
  /// <doc:ConfiguringTimeoutsAndResumption> for details:
  ///
  /// @Snippet(path: "ConfigureTimeouts", slice: "resumePolicy")
  ///
  /// - Parameter maximumDuration: The maximum wall-clock duration allowed from ``ResumeState/start``.
  /// - Returns: A decorated resume policy enforcing `maximumDuration`.
  public func withTimeLimit(_ maximumDuration: Duration) -> LimitedElapsedTime<Self> {
    LimitedElapsedTime(_inner: self, maximumDuration: maximumDuration)
  }
}
