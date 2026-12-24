-- Optional EDGE_CHILD device for a secondary outlet on a multi-outlet plug.
--
-- The parent keeps its component (and any routines that use it); the child
-- is a plain switch for that one outlet, which lets voice assistants
-- (Alexa, Google Home) list the outlet as its own device. Off by default:
-- the child is only created when the parent's boolean preference is on, and
-- removed again when it is turned off.
--
-- Uses the dynamic_endpoint_children runtime hooks (allow_child_devices,
-- is_expected_child, create_child_devices, child_runtime_start,
-- child_refresh, child_switch_command).

local zcl = require "protocol.zcl"
local emit = require "capabilities.events.all"
local capabilities = require "st.capabilities"

local outlet_child = {}

local PROFILE = "plugs-outlet-child"
local PENDING_PREFIX = "_outlet_child_pending_"
local PENDING_SECONDS = 30
local CLUSTER_ON_OFF = 0x0006
local ATTR_ON_OFF = 0x0000

local function enabled(device, preference)
  local preferences = device.preferences
  return type(preferences) == "table" and preferences[preference] == true
end

local function only_main_switch(child)
  local components = child.profile and child.profile.components
  if type(components) ~= "table" or components.main == nil then return false end
  for id in pairs(components) do if id ~= "main" then return false end end
  return type(child.supports_capability_by_id) == "function" and
    child:supports_capability_by_id("switch", "main")
end

local function child_for(parent, component)
  if type(parent) ~= "table" or type(parent.get_child_by_parent_assigned_key) ~= "function" then
    return nil
  end
  return parent:get_child_by_parent_assigned_key(component)
end

local function parent_of(child, component)
  if type(child) ~= "table" or child.parent_assigned_child_key ~= component or
      type(child.get_parent_device) ~= "function" then
    return nil
  end
  return child:get_parent_device()
end

local function mirror(parent, component, child)
  local value = parent:get_latest_state(component, capabilities.switch.ID, capabilities.switch.switch.NAME)
  if value == "on" then
    child:emit_event(capabilities.switch.switch.on())
  elseif value == "off" then
    child:emit_event(capabilities.switch.switch.off())
  end
end

-- spec = { component = "switch2", endpoint = 2, label = "Outlet 2",
--          preference = "outletChildDevices" }
function outlet_child.attach(definition, spec)
  local component, endpoint, preference = spec.component, spec.endpoint, spec.preference
  local switch_event = emit.switch()

  -- Mirror the outlet's on/off reports onto the child as well as the parent.
  local wrapped = false
  for _, mapping in ipairs(definition.zcl_clusters) do
    if type(mapping) == "table" and mapping.cluster_id == CLUSTER_ON_OFF and
        mapping.attribute_id == ATTR_ON_OFF and mapping.component == component then
      local parent_emit = mapping.emit or switch_event
      mapping.emit = function(device, value, ...)
        local child = child_for(device, component)
        if child ~= nil and only_main_switch(child) then
          child:emit_event(switch_event(child, value, ...))
        end
        return parent_emit(device, value, ...)
      end
      wrapped = true
    end
  end
  assert(wrapped, "outlet_child: no on/off mapping for component " .. tostring(component))

  local auxiliary = definition.auxiliary_profiles or {}
  auxiliary[#auxiliary + 1] = PROFILE
  definition.auxiliary_profiles = auxiliary
  definition.allow_child_devices = true

  local function sync(driver, device)
    if type(driver) ~= "table" then return end
    local child = child_for(device, component)
    if enabled(device, preference) then
      if child ~= nil then
        mirror(device, component, child)
        return
      end
      local field = PENDING_PREFIX .. component
      local last, now = device:get_field(field), os.time()
      if type(last) == "number" and now >= last and now - last < PENDING_SECONDS then return end
      device:set_field(field, now, { persist = false })
      driver:try_create_device({
        type = "EDGE_CHILD",
        parent_device_id = device.id,
        parent_assigned_child_key = component,
        profile = PROFILE,
        label = string.format("%s %s", device.label or "Plug", spec.label),
        vendor_provided_label = spec.label,
      })
    elseif child ~= nil and type(driver.try_delete_device) == "function" then
      driver:try_delete_device(child.id)
    end
  end

  definition.create_child_devices = sync

  local previous_preferences_changed = definition.preferences_changed
  definition.preferences_changed = function(device, old_preferences, driver)
    if previous_preferences_changed ~= nil then
      previous_preferences_changed(device, old_preferences, driver)
    end
    local old = type(old_preferences) == "table" and old_preferences[preference] == true
    if old ~= enabled(device, preference) then sync(driver, device) end
  end

  definition.is_expected_child = function(parent, child)
    return child.parent_assigned_child_key == component and only_main_switch(child)
  end

  definition.child_runtime_start = function(child, _, parent)
    if parent ~= nil and child.parent_assigned_child_key == component then
      parent:set_field(PENDING_PREFIX .. component, nil)
      mirror(parent, component, child)
    end
  end

  definition.child_refresh = function(child)
    local parent = parent_of(child, component)
    if parent == nil then return false end
    zcl.read_attribute(parent, CLUSTER_ON_OFF, ATTR_ON_OFF, endpoint)
    return true
  end

  -- Send the command to the parent's outlet; the plug's report updates both.
  definition.child_switch_command = function(child, command, on)
    local parent = parent_of(child, component)
    if parent == nil or type(command) ~= "table" or command.component ~= "main" or
        type(on) ~= "boolean" then
      return false
    end
    return zcl.send_named_command(parent, definition.zcl_clusters, "switch", on, {
      component_id = component,
      zcl_clusters = definition.zcl_clusters,
    })
  end

  return definition
end

return outlet_child
