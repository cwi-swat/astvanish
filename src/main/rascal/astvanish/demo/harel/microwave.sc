-> Unplugged {
  plug/showClock -> Operating
}

Operating {
  unplug/blank -> Unplugged

  -> DoorClosed {
    open -> DoorOpen

    -> Idle {
      digit/showTime -> Programmed
    }
    Programmed {
      digit/showTime -> Programmed
      clear/showClock -> Idle
      start/heatOn -> Cooking
    }
    Cooking {
      open/interrupt -> Paused
      stop/heatOff -> Suspended
      timeout/heatOff -> Done
    }
    Suspended {
      start/heatOn -> Cooking
      clear/showClock -> Idle
    }
    Done {
      digit/showTime -> Programmed
      clear/showClock -> Idle
    }
  }
  DoorOpen {
    -> Ajar { close -> DoorClosed }
    Paused { close -> Suspended }
  }

  |

  -> LightOff {
    open -> LightOn
    heatOn -> LightOn
  }
  LightOn {
    close -> LightOff
    heatOff -> LightOff
  }

  |

  -> High { power -> Medium }
  Medium { power -> Low }
  Low { power -> High }
}
