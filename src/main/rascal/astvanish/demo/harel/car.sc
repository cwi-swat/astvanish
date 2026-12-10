-> Off {
  ignitionOn/chime -> On

  -> Locked {
    unlock/blinkTwice -> Unlocked
    remoteStart/blinkOnce -> Idling
    forcedEntry/sirenOn -> Alarm
  }
  Unlocked {
    lock/blinkOnce -> Locked
  }
  Alarm {
    unlock/sirenOff -> Unlocked
  }
}

On {
  ignitionOff/engineStop -> Unlocked

  -> Idling {
    shiftDrive -> Moving
    shiftReverse/cameraOn -> Reversing
  }
  Reversing {
    shiftPark/cameraOff -> Idling
    shiftDrive/cameraOff -> Moving
  }
  Moving {
    shiftPark -> Idling

    -> Manual {
      setCruise/holdSpeed -> Cruising
    }
    Cruising {
      brake/disengage -> CruiseStandby
      cancel/disengage -> CruiseStandby
      accelerate/increaseSpeed -> Cruising
      decelerate/decreaseSpeed -> Cruising
    }
    CruiseStandby {
      resume/resumeSpeed -> Cruising
      setCruise/holdSpeed -> Cruising
      cruiseOff -> Manual
    }
  }

  |

  -> BrakeLightsOff { brake -> BrakeLightsOn }
  BrakeLightsOn { release -> BrakeLightsOff }

  |

  -> HeadlightsOff { lightSwitch -> SideLights }
  SideLights { lightSwitch -> LowBeam }
  LowBeam {
    lightSwitch -> HeadlightsOff
    highBeam -> HighBeam
  }
  HighBeam {
    highBeam -> LowBeam
    lightSwitch -> HeadlightsOff
  }

  |

  -> WipersOff { wiperUp -> Intermittent }
  Intermittent {
    wiperUp -> Slow
    wiperDown -> WipersOff
  }
  Slow {
    wiperUp -> Fast
    wiperDown -> Intermittent
  }
  Fast { wiperDown -> Slow }

  |

  -> SignalOff {
    left/tick -> SignalLeft
    right/tick -> SignalRight
  }
  SignalLeft {
    left -> SignalOff
    right/tick -> SignalRight
  }
  SignalRight {
    right -> SignalOff
    left/tick -> SignalLeft
  }

  |

  -> Screen {
    cameraOn -> RearView

    -> Media {
      navButton -> Navigation
      -> Radio { source -> Streaming }
      Streaming { source -> Radio }
    }
    Navigation {
      mediaButton -> Media
      -> Browsing { destination/computeRoute -> Guiding }
      Guiding {
        arrived/announce -> Browsing
        cancelRoute -> Browsing
      }
    }
  }
  RearView { cameraOff -> Screen }

  |

  -> Climate {
    -> FanOff { fanUp -> FanLow }
    FanLow {
      fanUp -> FanHigh
      fanDown -> FanOff
    }
    FanHigh { fanDown -> FanLow }

    |

    -> AcOff { ac/compressorOn -> AcOn }
    AcOn { ac/compressorOff -> AcOff }
  }
}
