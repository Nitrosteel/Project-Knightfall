-- Original script by Nebulox.
-- Modified by Nitrosteel, using Claude Sonnet 5.5.
--
-- Last edited on 01/01/2027 10:46 (UTC+8)

require "/scripts/vec2.lua"
require "/scripts/util.lua"

--Share of a recoil's duration spent rising to its peak, the rest is the ease back to level
local KF_RECOIL_RISE = 0.25
local KF_TWO_PI = 2 * math.pi

--Engine audio states. The names are the "engineAudio" config keys. Where a state has a "next",
--it hands over to that state once its ramp has finished
local KF_ENGINE_STATES = {
  off = {},
  powerUp = {next = "idle"},
  idle = {},
  accelerate = {next = "moving"},
  moving = {},
  decelerate = {next = "idle"},
  powerDown = {next = "off"}
}

--Starting values for the engine audio levels, replaced by whatever the "engineAudio" config gives
--"treads" holds the levels of the treadsLoop sound, which is only audible while the tank is moving
local KF_ENGINE_DEFAULTS = {
  off = {volume = 0.0, pitch = 0.5},
  powerUp = {volume = 0.6, pitch = 1.0, rampTime = 3.0, treads = {volume = 0.0, pitch = 1.0}},
  idle = {volume = 0.6, pitch = 1.0, rampTime = 1.0, treads = {volume = 0.0, pitch = 1.0}},
  accelerate = {volume = 1.0, pitch = 1.5, rampTime = 2.0, treads = {volume = 0.6, pitch = 0.8}},
  moving = {volume = 0.9, pitch = 1.3, rampTime = 1.5, treads = {volume = 0.9, pitch = 1.0}},
  decelerate = {volume = 0.6, pitch = 0.9, rampTime = 1.5, treads = {volume = 0.5, pitch = 0.9}},
  powerDown = {volume = 0.0, pitch = 0.4, rampTime = 3.0, treads = {volume = 0.0, pitch = 1.0}}
}

function init()
  self.levelApproachFactor = config.getParameter("levelApproachFactor")
  self.angleApproachFactor = config.getParameter("angleApproachFactor")
  self.maxGroundSearchDistance = config.getParameter("maxGroundSearchDistance")
  self.maxAngle = config.getParameter("maxAngle") * math.pi / 180
  self.backSpringPositions = config.getParameter("backSpringPositions")
  self.frontSpringPositions = config.getParameter("frontSpringPositions")

  --STATS
  self.materialKind = config.getParameter("materialKind", {})
  self.stats = config.getParameter("stats", {})
  self.weaponry = config.getParameter("weaponry", {})

  --Assume maxhealth
  if not (storage.health) then
    local startHealthFactor = config.getParameter("startHealthFactor")

    if (startHealthFactor == nil) then
       storage.health = self.stats.health
    else
       storage.health = math.min(startHealthFactor * self.stats.health, self.stats.health)
    end
  end

  self.currentFrame = 1
  self.trackFrames = config.getParameter("trackFrames", 4)
  self.trackFrameCycle = config.getParameter("trackFrameCycle", 4)
  animator.setGlobalTag("trackFrame", self.currentFrame)

  self.moveSpeed = config.getParameter("moveSpeed")
  self.groundForce = config.getParameter("groundForce")

  --Optional acceleration and deceleration (speed gained or lost per second, acceleration tops out at moveSpeed)
  --Without them the tank jumps straight to full speed and stops at once
  self.acceleration = config.getParameter("acceleration")
  self.deceleration = config.getParameter("deceleration")
  self.driveSpeed = 0
  self.lastMoveDir = 0

  self.movementSettings = config.getParameter("movementSettings")
  self.occupiedMovementSettings = config.getParameter("occupiedMovementSettings")

  --Hitbox facing: the collision poly is mirrored when the tank faces left
  local emptyPoly = self.movementSettings and self.movementSettings.collisionPoly
  local occupiedPoly = (self.occupiedMovementSettings and self.occupiedMovementSettings.collisionPoly) or emptyPoly
  self.emptyHitbox = {normal = emptyPoly, mirrored = emptyPoly and KFMirrorPoly(emptyPoly)}
  self.occupiedHitbox = {normal = occupiedPoly, mirrored = occupiedPoly and KFMirrorPoly(occupiedPoly)}
  self.flipped = false
  self.recoilKick = 0

  --Unstick: optional stall detector that hops the tank over small ledges it has snagged on
  --Off unless the vehicle config has an "unstick" block with "enabled" set to true
  self.unstick = nil
  self.stallDirection = 0
  self.stallTimer = 0
  self.stallOrigin = {0, 0}
  self.unstickCooldown = 0
  local unstick = config.getParameter("unstick")
  if unstick and unstick.enabled then
    if occupiedPoly and world.polyCollision and world.gravity then
      self.unstick = {
        stallTime = unstick.stallTime or 0.2,
        stallSpeedFraction = unstick.stallSpeedFraction or 0.2,
        stepHeight = unstick.stepHeight or 1.5,
        cooldown = unstick.cooldown or 0.75
      }
    else
      sb.logInfo("%s: unstick disabled (needs a collisionPoly in movementSettings)", config.getParameter("name", "Unknown Tank"))
    end
  end

  --Optional engine audio (see KFEngineAudio), a tank without an "engineAudio" block makes no engine sounds
  --Two looping sounds, "engineLoop" and "treadsLoop", have their volume and pitch ramped to the levels of each engine state
  self.engineAudio = nil
  self.engineState = "off"
  self.engineTimer = 0
  self.graceTimer = nil
  self.audioHadDriver = false
  self.moveDir = 0
  self.treadsPlaying = false
  self.treadsStopTimer = nil
  local engineAudio = config.getParameter("engineAudio")
  if engineAudio then
    self.engineAudio = {gracePeriod = engineAudio.gracePeriod or 7}
    for state, defaults in pairs(KF_ENGINE_DEFAULTS) do
      self.engineAudio[state] = sb.jsonMerge(defaults, engineAudio[state] or {})
    end
  end

  --Camera shake (see KFCameraShakeUpdate). Off unless the vehicle config has a "cameraShake" block
  --"level" scales every shake (0 turns them all off), "group" names the animation's shake group,
  --"movement" adds a shake while driving
  self.cameraShake = nil
  local cameraShake = config.getParameter("cameraShake")
  if cameraShake then
    local group = cameraShake.group or "screenShake"
    local level = math.max(0, tonumber(cameraShake.level) or 1)
    if not pcall(animator.resetTransformationGroup, group) then
      sb.logError("%s: camera shake needs a transformation group '%s' in the animation", config.getParameter("name", "Unknown Tank"), group)
    elseif level > 0 then
      self.cameraShake = {group = group, level = level, offset = {0, 0}, movePhase = 0, moveEnvelope = 0}
      if cameraShake.movement then
        local movement = type(cameraShake.movement) == "table" and cameraShake.movement or {}
        self.cameraShake.movement = sb.jsonMerge({amplitude = 0.1, frequency = 12, verticalRatio = 0.6, startSpeed = 1, fullSpeed = 20, response = 12}, movement)
      end
    end
  end

  self.aimDirection = 1
  self.angle = 0
end

function update(dt)
  --Track speed is measured relative to the way the tank faces, so forward always plays the forward animation
  local trackVelocity = mcontroller.xVelocity() * (self.flipped and -1 or 1)
  self.currentFrame = (self.currentFrame + trackVelocity * dt / self.trackFrameCycle) % self.trackFrames
  animator.setGlobalTag("trackFrame", math.floor(self.currentFrame) + 1)

  --Recoil kick for this tick (stays 0 unless a gun with a "recoil" block has fired)
  local recoilKick = KFRecoilKick(dt)
  local recoilChanged = recoilKick ~= self.recoilKick
  self.recoilKick = recoilKick

  --If at world limit terminate vehicle
  if mcontroller.atWorldLimit() then
    vehicle.destroy()
    sb.logInfo("%s, vehicle at world limit!", config.getParameter("name", "Unknown Tank"))
    return
  end

  --If health is zero, fucking die
  if storage.health <= 0 then
    animator.burstParticleEmitter("damageShards")
    animator.playSound("explode")
    vehicle.destroy()
  end

  local driver = vehicle.entityLoungingIn("drivingSeat")
  if driver then
    updateMovement()

    vehicle.setDamageTeam(world.entityDamageTeam(driver))
    mcontroller.applyParameters(self.occupiedMovementSettings)
    KFUpdateHitbox(true)
    vehicle.setInteractive(false)
  else
    self.stallDirection = 0
    self.lastMoveDir = 0
    self.driveSpeed = 0
    vehicle.setDamageTeam({type = "passive"})
    mcontroller.applyParameters(self.movementSettings)
    KFUpdateHitbox(false)
    if recoilChanged then
      KFApplyTilt()
    end
    vehicle.setInteractive(true)
  end
  KFEngineAudio(driver ~= nil, dt)
  KFCameraShakeUpdate(dt, driver ~= nil)

  updateWeapons()
end

function updateMovement()
  local aimOffset = world.distance(vehicle.aimPosition("drivingSeat"), mcontroller.position())[1]
  self.aimDirection = aimOffset > 0 and 1 or aimOffset < 0 and -1 or 0
  local flipped = self.aimDirection < 0
  animator.setFlipped(flipped)
  self.flipped = flipped

  local frontSpringDistance = minimumSpringDistance(self.frontSpringPositions)
  local backSpringDistance = minimumSpringDistance(self.backSpringPositions)
  if frontSpringDistance == self.maxGroundSearchDistance and backSpringDistance == self.maxGroundSearchDistance then
    self.angle = self.angle - self.angle * self.angleApproachFactor
  else
    --Front/back are relative to facing, so when flipped the left/right difference is front - back
    local levelDifference = self.flipped and (frontSpringDistance - backSpringDistance) or (backSpringDistance - frontSpringDistance)
    self.angle = self.angle + math.atan(levelDifference * self.levelApproachFactor)
    self.angle = math.min(math.max(self.angle, -self.maxAngle), self.maxAngle)
  end

  local moveDir = 0
  if vehicle.controlHeld("drivingSeat", "right") then
    moveDir = moveDir + 1
  end
  if vehicle.controlHeld("drivingSeat", "left") then
    moveDir = moveDir - 1
  end
  self.moveDir = moveDir

  if mcontroller.onGround() then
    if math.abs(moveDir) > 0 then
      animator.setAnimationState("body", "movement")
    else
      animator.setAnimationState("body", "idle")
    end
  end
  --Horizontal share of the drive speed along the tilted hull
  local xVel = vec2.rotate({KFDriveSpeed(moveDir), 0}, self.angle)[1]
  mcontroller.approachXVelocity(xVel, self.groundForce)

  mcontroller.setRotation(self.angle)
  KFApplyTilt()

  KFUnstick(moveDir)
end

--Mirror a collision poly on the X axis (vertex order is reversed to keep the winding direction)
function KFMirrorPoly(poly)
  local mirrored = {}
  for i = #poly, 1, -1 do
    mirrored[#mirrored + 1] = {-poly[i][1], poly[i][2]}
  end
  return mirrored
end

--Apply the collision poly that matches the way the tank is facing
function KFUpdateHitbox(occupied)
  local hitbox = occupied and self.occupiedHitbox or self.emptyHitbox
  local poly = self.flipped and hitbox.mirrored or hitbox.normal
  if poly then
    mcontroller.applyParameters({collisionPoly = poly})
  end
end

--Unstick: if a direction is held but the tank has barely travelled, hop it up and over the ledge
function KFUnstick(moveDir)
  local settings = self.unstick
  if not settings then
    return
  end

  local dt = script.updateDt()
  self.unstickCooldown = math.max(0, self.unstickCooldown - dt)

  --The stall window restarts whenever no direction is held or the direction changes
  if moveDir == 0 or moveDir ~= self.stallDirection then
    self.stallDirection = moveDir
    self.stallTimer = 0
    self.stallOrigin = mcontroller.position()
    return
  end

  self.stallTimer = self.stallTimer + dt
  if self.stallTimer < settings.stallTime then
    return
  end

  --Window finished: did the tank travel far enough to count as moving?
  local travelled = vec2.mag(world.distance(mcontroller.position(), self.stallOrigin))
  local required = math.abs(self.driveSpeed) * settings.stallSpeedFraction * settings.stallTime
  self.stallTimer = 0
  self.stallOrigin = mcontroller.position()
  if travelled >= required or self.unstickCooldown > 0 then
    return
  end

  --Only hop if the hull would fit one step higher, otherwise it is a wall
  if not KFUnstickClear(settings.stepHeight) then
    return
  end

  --Launch speed that peaks at stepHeight, with the horizontal speed pushing toward the held key
  local gravity = world.gravity(mcontroller.position()) * ((self.movementSettings and self.movementSettings.gravityMultiplier) or 1)
  mcontroller.setVelocity({moveDir * self.moveSpeed, math.sqrt(2 * gravity * settings.stepHeight)})
  self.driveSpeed = moveDir * self.moveSpeed --Full speed, so the drive doesn't brake the hop
  self.unstickCooldown = settings.cooldown
  world.debugPoint(mcontroller.position(), {0, 255, 0, 255})
end

--True if the hull, shifted up by the given height, touches no terrain (draws green or red in debug mode)
function KFUnstickClear(height)
  local hitbox = self.occupiedHitbox
  local poly = self.flipped and hitbox.mirrored or hitbox.normal
  local position = vec2.add(mcontroller.position(), {0, height})
  local worldPoly = {}
  for i, vertex in ipairs(poly) do
    worldPoly[i] = vec2.add(vec2.rotate(vertex, self.angle), position)
  end

  local clear = not world.polyCollision(worldPoly)
  if world.debugPoly then
    world.debugPoly(worldPoly, clear and {0, 255, 0, 255} or {255, 0, 0, 255})
  end
  return clear
end

--Rotate the hull sprites by the terrain tilt plus the recoil kick (the kick is visual only)
--The kick is nose-up when positive in both facings, because the group is mirrored when flipped
function KFApplyTilt()
  animator.resetTransformationGroup("rotation")
  animator.rotateTransformationGroup("rotation", (self.flipped and -self.angle or self.angle) + self.recoilKick)
end

--Advances every running gun recoil and returns the combined hull pitch in radians
function KFRecoilKick(dt)
  local kick = 0
  for _, arsenal in pairs(self.weaponry) do
    for _, subArsenal in pairs(arsenal) do
      for _, gun in pairs(subArsenal) do
        if gun.recoilElapsed then
          gun.recoilElapsed = gun.recoilElapsed + dt
          if gun.recoilElapsed >= gun.recoilDuration then
            gun.recoilElapsed = nil
            gun.recoilLevel = 0
          else
            gun.recoilLevel = KFRecoilShape(gun.recoilElapsed, gun.recoilDuration)
            kick = kick + gun.recoilLevel * math.rad(gun.recoil.pitch)
          end
        end
      end
    end
  end
  return kick
end

--Recoil curve from 0 to 1: a quick rise to the peak, then a smooth ease back to level
function KFRecoilShape(elapsed, duration)
  local riseTime = duration * KF_RECOIL_RISE
  if elapsed >= duration then
    return 0
  elseif elapsed < riseTime then
    return math.sin(elapsed / riseTime * math.pi / 2)
  end
  local fall = (elapsed - riseTime) / (duration - riseTime)
  return 0.5 + 0.5 * math.cos(fall * math.pi)
end

--Target drive speed along the hull for this tick (signed, never above moveSpeed)
--"acceleration" ramps the speed up and "deceleration" ramps it down once the keys are released
--Without them the speed jumps straight to full speed, or straight to zero
function KFDriveSpeed(moveDir)
  local dt = script.updateDt()

  --Keys released: coast down from the real speed, or stop at once without "deceleration"
  if moveDir == 0 then
    if self.deceleration then
      if self.lastMoveDir ~= 0 then
        self.driveSpeed = mcontroller.xVelocity()
      end
      local step = self.deceleration * dt
      self.driveSpeed = self.driveSpeed - math.max(-step, math.min(step, self.driveSpeed))
    else
      self.driveSpeed = 0
    end
    self.lastMoveDir = 0
    return self.driveSpeed
  end

  local topSpeed = moveDir * self.moveSpeed
  if not self.acceleration then
    self.driveSpeed = topSpeed
    self.lastMoveDir = moveDir
    return self.driveSpeed
  end

  --New press or direction change: carry on from the current speed if already moving that way
  --(or braking through zero when "deceleration" is set), otherwise start from a standstill
  if moveDir ~= self.lastMoveDir then
    local velocity = mcontroller.xVelocity()
    self.driveSpeed = (velocity * moveDir > 0 or self.deceleration) and velocity or 0
    self.lastMoveDir = moveDir
  end

  --Opposing the held direction means braking, otherwise accelerating
  local rate = (self.driveSpeed * moveDir < 0 and self.deceleration) or self.acceleration
  local step = rate * dt
  self.driveSpeed = self.driveSpeed + math.max(-step, math.min(step, topSpeed - self.driveSpeed))
  return self.driveSpeed
end

--Engine audio: hatch sounds, plus the looping "engineLoop" and "treadsLoop" whose volume and pitch are ramped to each engine state
--Pressing or releasing the move keys changes the state at once, powerUp / accelerate / decelerate / powerDown
--hand over to the next state when their ramp has finished
function KFEngineAudio(hasDriver, dt)
  local audio = self.engineAudio
  if not audio then
    return
  end

  --Driver enters or exits
  if hasDriver and not self.audioHadDriver then
    animator.playSound("hatchClose")
    self.graceTimer = nil
    if self.engineState == "off" or self.engineState == "powerDown" then
      KFEngineSet("powerUp")
    end
  elseif not hasDriver and self.audioHadDriver then
    animator.playSound("hatchOpen")
    self.graceTimer = audio.gracePeriod
  end
  self.audioHadDriver = hasDriver

  if self.engineState == "off" then
    return
  end

  --Moving means a move key is held, an empty tank counts as stopped
  local moving = hasDriver and self.moveDir ~= 0
  local state = self.engineState
  if moving and (state == "powerUp" or state == "idle") then
    KFEngineSet("accelerate")
  elseif moving and state == "decelerate" then
    KFEngineSet("moving")
  elseif not moving and (state == "accelerate" or state == "moving") then
    KFEngineSet("decelerate")
  end

  --States that ramp to the next one hand over when their ramp time is up
  if KF_ENGINE_STATES[self.engineState].next then
    self.engineTimer = self.engineTimer - dt
    if self.engineTimer <= 0 then
      KFEngineSet(KF_ENGINE_STATES[self.engineState].next)
    end
  end

  --The treads sound stops once a state without treads has finished fading it out
  if self.treadsStopTimer then
    self.treadsStopTimer = self.treadsStopTimer - dt
    if self.treadsStopTimer <= 0 then
      KFTreadsStop()
    end
  end

  --The engine stays on for the grace period after the driver left
  if self.graceTimer then
    self.graceTimer = self.graceTimer - dt
    if self.graceTimer <= 0 then
      self.graceTimer = nil
      KFEngineSet("powerDown")
    end
  end
end

--Ramp the engine and treads sounds to the levels of a state, over that state's rampTime
--Turning the engine on starts the loop from the "off" levels, going to "off" stops it
function KFEngineSet(newState)
  local audio = self.engineAudio

  if self.engineState == "off" then
    local off = audio.off
    animator.setSoundVolume("engineLoop", off.volume, 0)
    animator.setSoundPitch("engineLoop", off.pitch, 0)
    animator.playSound("engineLoop", -1)
    animator.setSoundVolume("engineLoop", off.volume, 0)
    animator.setSoundPitch("engineLoop", off.pitch, 0)
  end

  self.engineState = newState
  if newState == "off" then
    animator.stopAllSounds("engineLoop")
    KFTreadsStop()
    self.engineTimer = 0
    return
  end

  local settings = audio[newState]
  animator.setSoundVolume("engineLoop", settings.volume, settings.rampTime)
  animator.setSoundPitch("engineLoop", settings.pitch, settings.rampTime)
  self.engineTimer = settings.rampTime
  KFTreadsSet(settings)
end

--Ramp the treads sound to the treads levels of a state, over that state's rampTime
--It only plays while it can be heard: it starts silent when a state needs it,
--and stops once a state without treads has faded it out
function KFTreadsSet(settings)
  local treads = settings.treads
  if treads.volume > 0 and not self.treadsPlaying then
    animator.setSoundVolume("treadsLoop", 0, 0)
    animator.setSoundPitch("treadsLoop", treads.pitch, 0)
    animator.playSound("treadsLoop", -1)
    animator.setSoundVolume("treadsLoop", 0, 0)
    animator.setSoundPitch("treadsLoop", treads.pitch, 0)
    self.treadsPlaying = true
  end
  if not self.treadsPlaying then
    return
  end

  animator.setSoundVolume("treadsLoop", treads.volume, settings.rampTime)
  animator.setSoundPitch("treadsLoop", treads.pitch, settings.rampTime)
  if treads.volume > 0 then
    self.treadsStopTimer = nil
  else
    self.treadsStopTimer = settings.rampTime
  end
end

function KFTreadsStop()
  animator.stopAllSounds("treadsLoop")
  self.treadsPlaying = false
  self.treadsStopTimer = nil
end

--Camera shake. The driver's seat is anchored to an invisible part in its own transformation group ("screenShake" by
--default) and that group is nudged a little every tick. The seated player moves with the anchor, and because the
--seat's cameraFocus is turned off the camera follows the player, so the screen shakes.
--Nothing physical is touched: position, velocity, hitbox, aim and projectiles stay as they are.
--Guns with a "cameraShake" block shake the screen for every shot, and an optional "movement" block shakes it while driving.
--
--Referenced from Suzl's vehicles with permission. Big thanks and all the credits to Suzl.

--A shot starts its gun's shake at full strength, firing again before it has faded never makes it stronger
function KFCameraShakeStart(gun)
  local settings = gun.cameraShake
  if not self.cameraShake or type(settings) ~= "table" or (settings.amplitude or 0) <= 0 then
    return
  end
  gun.shakeAmplitude = settings.amplitude
end

--Adds up every running shake and moves the shake group by the result
--A gun's shake wobbles at its "frequency" and fades out at its "decay" rate, the movement shake fades in and out
--with the driving speed. Amplitudes are in blocks
function KFCameraShakeUpdate(dt, hasDriver)
  local shake = self.cameraShake
  if not shake then
    return
  end

  local x, y = 0, 0

  for _, arsenal in pairs(self.weaponry) do
    for _, subArsenal in pairs(arsenal) do
      for _, gun in pairs(subArsenal) do
        if gun.shakeAmplitude then
          local settings = gun.cameraShake
          gun.shakePhase = ((gun.shakePhase or 0) + KF_TWO_PI * (settings.frequency or 18) * dt) % KF_TWO_PI
          gun.shakeAmplitude = gun.shakeAmplitude * math.exp(-(settings.decay or 5) * dt)
          if gun.shakeAmplitude < 0.001 then
            gun.shakeAmplitude = nil
          else
            local gain = gun.shakeAmplitude * shake.level
            x = x + gain * math.cos(gun.shakePhase)
            y = y + gain * (settings.verticalRatio or 0.62) * math.sin(2 * gun.shakePhase)
          end
        end
      end
    end
  end

  --Driving shake: only while a move key is held, stronger the faster the tank goes
  local movement = shake.movement
  if movement then
    local target = 0
    if hasDriver and self.moveDir ~= 0 then
      local speedRange = math.max(movement.fullSpeed - movement.startSpeed, 0.001)
      target = util.clamp((math.abs(mcontroller.xVelocity()) - movement.startSpeed) / speedRange, 0, 1)
    end
    shake.moveEnvelope = shake.moveEnvelope + (target - shake.moveEnvelope) * (1 - math.exp(-movement.response * dt))
    if target == 0 and shake.moveEnvelope < 0.00005 then
      shake.moveEnvelope = 0
    end
    if shake.moveEnvelope > 0 then
      shake.movePhase = (shake.movePhase + KF_TWO_PI * movement.frequency * dt) % KF_TWO_PI
      local gain = movement.amplitude * shake.level * shake.moveEnvelope
      x = x + gain * math.cos(shake.movePhase)
      y = y + gain * movement.verticalRatio * math.sin(2 * shake.movePhase)
    end
  end

  --Only touch the group when the shake changed, a settled vehicle leaves it alone
  if x ~= shake.offset[1] or y ~= shake.offset[2] then
    animator.resetTransformationGroup(shake.group)
    if x ~= 0 or y ~= 0 then
      animator.translateTransformationGroup(shake.group, {x, y})
    end
    shake.offset = {x, y}
  end
end

function minimumSpringDistance(points)
  local min = nil
  for _, point in ipairs(points) do
    if self.flipped then
      point = {-point[1], point[2]}
    end
    point = vec2.rotate(point, self.angle)
    point = vec2.add(point, mcontroller.position())
    local d = distanceToGround(point)
    if min == nil or d < min then
      min = d
    end
  end
  return min
end

function distanceToGround(point)
  local endPoint = vec2.add(point, {0, -self.maxGroundSearchDistance})

  world.debugLine(point, endPoint, {255, 255, 0, 255})
  local intPoint = world.lineCollision(point, endPoint)

  if intPoint then
    world.debugPoint(intPoint, {255, 255, 0, 255})
    return point[2] - intPoint[2]
  else
    return self.maxGroundSearchDistance
  end
end

function updateWeapons()
  for seat, arsenal in pairs(self.weaponry) do
    local aim = vehicle.aimPosition(seat)
    local seatOccupied = not not vehicle.entityLoungingIn(seat)
    for arsenalTrigger, subArsenal in pairs(arsenal) do
      for gunName, gun in pairs(subArsenal) do
        --Guns start ready to fire
        gun.fireTimer = math.max(0, (gun.fireTimer or 0) - script.updateDt())

        --Guns follow the cursor while someone sits in their seat. Otherwise they keep their last angle, which starts
        --at 0 (inside the gun's limits), because an empty seat has no cursor to aim at
        if seatOccupied and gun.aimAngleMinMax then
          local aimSource = vec2.add(mcontroller.position(), animator.partPoint(gun.animationPart or gunName, "rotationCenter"))
          local mouseDir = vec2.norm(world.distance(aim, aimSource))

          local aimAngle = math.atan(mouseDir[2], math.abs(mouseDir[1])) + (self.aimDirection < 0 and self.angle or -self.angle)
          gun.aimAngle = util.clamp(aimAngle, math.rad(gun.aimAngleMinMax[1]), math.rad(gun.aimAngleMinMax[2]))
        elseif not gun.aimAngle then
          gun.aimAngle = KFRestAngle(gun)
        end

        local rotCenter = animator.partPoint(gun.animationPart or gunName, "rotationCenter")
        rotCenter[1] = rotCenter[1] * self.aimDirection
        animator.resetTransformationGroup(gun.transGroup or gunName)
        animator.rotateTransformationGroup(gun.transGroup or gunName, gun.aimAngle, rotCenter)

        KFBurstStep(gunName, gun, seatOccupied)
      end

      local triggers = KFSplitString(arsenalTrigger, ":")
      local triggersHeld = true
      for _, trigger in ipairs(triggers) do
        if not vehicle.controlHeld(seat, trigger) then
          triggersHeld = false
        end
      end
      if triggersHeld then
        for gunName, gun in pairs(subArsenal) do
          fireSubarsenal(gunName, gun)
        end
      end
    end
  end
end

--Angle a gun rests at before it has been aimed: 0, kept inside its aim limits
function KFRestAngle(gun)
  if not gun.aimAngleMinMax then
    return 0
  end
  return util.clamp(0, math.rad(gun.aimAngleMinMax[1]), math.rad(gun.aimAngleMinMax[2]))
end

--Separate the string into chunks based on where separator or ? is
function KFSplitString(string, separator)
  local separator, fields = separator or "?", {}
  local pattern = string.format("([^%s]+)", separator)
  string:gsub(pattern, function(c) fields[#fields+1] = c end)
  return fields
end

--Fire a gun that is ready. A burst gun ("burstCount" above 1) fires its first shot now and the rest in KFBurstStep
--The cooldown (fireTime) starts with the burst, a gun with no projectileType only aims and never fires
function fireSubarsenal(gunName, gun)
  if gun.fireTimer ~= 0 or gun.burstLeft or not gun.projectileType then
    return
  end

  gun.fireTimer = gun.fireTime or 0
  KFFireShot(gunName, gun)
  if (gun.burstCount or 1) > 1 then
    gun.burstLeft = gun.burstCount - 1
    gun.burstTimer = gun.burstTime or 0.1
  end
end

--Fires the remaining shots of a burst as their delays pass. A started burst finishes even if the trigger is
--released, but it is cancelled when the seat is left
function KFBurstStep(gunName, gun, seatOccupied)
  if not gun.burstLeft then
    return
  end
  if not seatOccupied then
    gun.burstLeft = nil
    return
  end

  gun.burstTimer = gun.burstTimer - script.updateDt()
  if gun.burstTimer <= 0 then
    KFFireShot(gunName, gun)
    gun.burstLeft = gun.burstLeft - 1
    if gun.burstLeft > 0 then
      gun.burstTimer = gun.burstTimer + (gun.burstTime or 0.1)
    else
      gun.burstLeft = nil
    end
  end
end

--Position of a point property (such as fireOffset) on a gun's animation part, or nil if the part or property is missing
--A missing one is reported once in the log, naming the gun and part, instead of failing on every tick
function KFGunPoint(gunName, gun, property)
  local partName = gun.animationPart or gunName
  local ok, point = pcall(animator.partPoint, partName, property)
  if not ok or not point then
    if not gun["missing_" .. property] then
      gun["missing_" .. property] = true
      sb.logError("%s: gun '%s' needs a '%s' property on animation part '%s'", config.getParameter("name", "Unknown Tank"), gunName, property, partName)
    end
    return nil
  end
  return point
end

--One shot of a gun: its projectiles, sounds, particles, recoil and animation states
function KFFireShot(gunName, gun)
  local fireOffset = KFGunPoint(gunName, gun, "fireOffset")
  if not fireOffset then
    return
  end
  local gunTip = vec2.add(mcontroller.position(), fireOffset)

  fireProjectile(gun.projectileType, gun.projectileParams, gun.inaccuracy, gunTip, gun.projectileCount, util.wrapAngle(gun.aimAngle - (self.aimDirection < 0 and self.angle or -self.angle)))

  for _, sound in ipairs(gun.playSounds or {}) do
    animator.playSound(sound)
  end
  for _, emitter in ipairs(gun.burstParticleEmitters or {}) do
    animator.burstParticleEmitter(emitter)
  end

  --Recoil: pitch the hull. A kick that is still running is continued from its current level, so rapid fire doesn't snap the hull back
  if gun.recoil and gun.recoil.pitch and gun.recoil.pitch ~= 0 then
    gun.recoilDuration = math.max(gun.recoil.pitchTime or 0.8, 0.05)
    local level = math.min(math.max(gun.recoilLevel or 0, 0), 1)
    gun.recoilElapsed = gun.recoilDuration * KF_RECOIL_RISE * (2 / math.pi) * math.asin(level)
  end
  KFCameraShakeStart(gun)
  for animation, state in pairs(gun.setAnimationStates or {}) do
    animator.setAnimationState(animation, type(state) == "table" and state[1] or state,type(state) == "table" and state[2] or false)
  end
end

function fireProjectile(projectileType, projectileParams, inaccuracy, firePosition, projectileCount, aimAngle)
  local params = sb.jsonMerge(self.projectileParameters, projectileParams or {})
  params.speed = util.randomInRange(params.speed)

  if not projectileType then
    projectileType = self.projectileType
  end
  if type(projectileType) == "table" then
    projectileType = projectileType[math.random(#projectileType)]
  end

  local projectileId = 0
  for i = 1, (projectileCount or self.projectileCount) do
    if params.timeToLive then
      params.timeToLive = util.randomInRange(params.timeToLive)
    end

    projectileId = world.spawnProjectile(
        projectileType,
        firePosition,
        entity.id(),
        aimVector(inaccuracy or self.inaccuracy or 0, aimAngle),
        false,
        params
      )
  end
  return projectileId
end

function aimVector(inaccuracy, aimAngle)
  local aimVector = vec2.rotate({1, 0}, aimAngle + sb.nrand(inaccuracy, 0))
  aimVector[1] = aimVector[1] * self.aimDirection
  return aimVector
end

--Determine damage taken, resistances and other functions
function applyDamage(damageRequest)
  --Determine how much damage was taken
  local damage = 0
  if damageRequest.damageType == "Damage" then
    damage = damage + root.evalFunction2("protection", damageRequest.damage, self.stats.protection)
  elseif damageRequest.damageType == "IgnoresDef" then
    damage = damage + damageRequest.damage
  else
    return {}
  end

  local elementalStat = root.elementalResistance(damageRequest.damageSourceKind)
  local resistance = self.stats.elementalResistances and self.stats.elementalResistances[elementalStat] or 0.0
  damage = damage - (resistance * damage)

  local knockbackFactor = (1 - (self.stats.grit or 0.0))

  local knockbackMomentum = vec2.mul(damageRequest.knockbackMomentum, knockbackFactor)
  local knockback = vec2.mag(knockbackMomentum)
  if knockback > self.stats.knockbackThreshold or 1.0 then
    local dir = knockbackMomentum[1] > 0 and 1 or -1
    mcontroller.addMomentum({dir * knockback / 1.41, knockback / 1.41})
  end

  local healthLost = math.min(damage, storage.health)
  storage.health = storage.health - healthLost

  --Return the modified damage request
  return {{
    sourceEntityId = damageRequest.sourceEntityId,
    targetEntityId = entity.id(),
    position = mcontroller.position(),
    damageDealt = damage,
    healthLost = healthLost,
    hitType = storage.health <= 0 and "Kill" or "Hit",
    damageSourceKind = damageRequest.damageSourceKind,
    targetMaterialKind = self.materialKind,
    killed = storage.health <= 0
  }}
end